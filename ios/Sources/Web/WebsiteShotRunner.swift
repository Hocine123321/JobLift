import Foundation
import UIKit
import WebKit

/// Captures one screenshot of a web page with WKWebView.
///
/// The web view lives in a real UIWindow attached to a connected scene. WebKit
/// throttles timers and rendering when the view is detached, and iOS can still
/// pause the app in the background or with the screen locked; failures include
/// the URL, reason and stage.
/// Full-page output is capped at 16384 px tall and 64 megapixels in total.
private enum WebsiteShotLimits {
    static let maxFullPageHeightPixels = 16_384
    static let maxOutputPixels = 64_000_000
    static let blankVarianceThreshold = 2.0
}

@MainActor
final class WebsiteShotRunner: NSObject, WKNavigationDelegate {
    private let spec: WebShotSpec
    private var window: UIWindow?
    private var webView: WKWebView?
    private var progressObservation: NSKeyValueObservation?
    private var loadContinuation: CheckedContinuation<Void, Error>?
    private var loadFinished = false
    private var progressHandler: ((Double) -> Void)?
    private var lastHTTPStatus: Int?

    init(spec: WebShotSpec) {
        self.spec = spec
        super.init()
    }

    /// Loads the page, waits `wait_ms`, captures and writes the image to
    /// `outputURL`. Returns the pixel dimensions of the written image.
    func capture(to outputURL: URL, progress: @escaping (Double) -> Void) async throws -> (width: Int, height: Int) {
        progressHandler = progress
        defer { cleanup() }
        guard let scene = WebsiteShotRunner.attachedScene() else {
            throw JobFailure(
                code: "APP_BACKGROUNDED",
                message: "No window scene for \(spec.url.absoluteString); open JobLift and try again.",
                retryable: true
            )
        }

        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.websiteDataStore = .nonPersistent()
        let viewport = CGRect(x: 0, y: 0, width: CGFloat(spec.width), height: CGFloat(spec.height))
        let webView = WKWebView(frame: viewport, configuration: configuration)
        webView.navigationDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = true
        webView.scrollView.bounces = false
        webView.allowsBackForwardNavigationGestures = false
        self.webView = webView

        let window = UIWindow(windowScene: scene)
        window.frame = viewport
        window.windowLevel = .normal + 1
        window.backgroundColor = .clear
        window.rootViewController = UIViewController()
        window.rootViewController?.view.backgroundColor = .clear
        window.rootViewController?.view.addSubview(webView)
        window.isHidden = false
        self.window = window

        progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] _, change in
            let value = change.newValue ?? 0
            Task { @MainActor [weak self] in
                self?.report(0.45 * min(1, max(0, value)))
            }
        }
        report(0.02)
        try Task.checkCancellation()

        let timeoutSeconds = max(20.0, Double(spec.waitMilliseconds) / 1000.0 + 20.0)
        let url = spec.url
        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.finishLoad(.failure(JobFailure(
                code: "PAGE_LOAD_TIMEOUT",
                message: "PAGE_LOAD_TIMEOUT: \(url.absoluteString) did not finish loading within \(String(format: "%.1f", timeoutSeconds)) s.",
                retryable: true
            )))
        }
        defer { timeoutTask.cancel() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if loadFinished {
                    continuation.resume()
                } else {
                    loadContinuation = continuation
                    webView.load(URLRequest(
                        url: url,
                        cachePolicy: .reloadIgnoringLocalCacheData,
                        timeoutInterval: 30
                    ))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finishLoad(.failure(CancellationError()))
            }
        }
        timeoutTask.cancel()
        try Task.checkCancellation()
        report(0.5)

        // Plain JSON/text documents render black-on-transparent in WKWebView;
        // give non-HTML documents an explicit readable style.
        _ = try? await webView.evaluateJavaScript(WebsiteShotRunner.readableDocumentScript)
        try Task.checkCancellation()

        if spec.waitMilliseconds > 0 {
            try await Task.sleep(nanoseconds: UInt64(spec.waitMilliseconds) * 1_000_000)
        }
        try Task.checkCancellation()
        report(0.6)

        let image: UIImage
        let exactHeight: Bool
        if spec.fullPage {
            let measured = try await measureDocumentHeight(webView)
            let contentHeight = max(spec.height, min(measured, Self.maxContentHeight(for: spec)))
            let outputHeight = min(
                Self.maxOutputHeightPixels(for: spec),
                max(spec.scaledHeight, Int((Double(contentHeight) * spec.scale).rounded()))
            )
            image = try await captureFullPage(
                webView,
                contentHeight: contentHeight,
                pixelWidth: spec.scaledWidth,
                pixelHeight: outputHeight
            )
            exactHeight = false
        } else {
            let snapshot = try await takeSnapshot(webView)
            report(0.75)
            image = normalise(snapshot, width: spec.scaledWidth, height: spec.scaledHeight)
            exactHeight = true
        }
        report(0.85)
        return try await finishCapture(
            image: image,
            to: outputURL,
            expectedWidth: spec.scaledWidth,
            expectedHeight: spec.scaledHeight,
            exact: exactHeight
        )
    }

    // MARK: - Capture helpers

    private func finishCapture(
        image: UIImage,
        to outputURL: URL,
        expectedWidth: Int,
        expectedHeight: Int,
        exact: Bool
    ) async throws -> (width: Int, height: Int) {
        let blank = await Task.detached(priority: .userInitiated) {
            WebsiteShotRunner.isBlank(image)
        }.value
        if blank {
            throw JobFailure(
                code: "SHOT_BLANK",
                message: "SHOT_BLANK: \(spec.url.absoluteString) rendered a single blank colour (\(expectedWidth)×\(expectedHeight)).",
                retryable: false
            )
        }

        let format = spec.format
        let quality = spec.quality
        let encoded: Data? = await Task.detached(priority: .userInitiated) {
            switch format {
            case .png:
                return image.pngData()
            case .jpeg:
                return image.jpegData(compressionQuality: CGFloat(quality) / 100.0)
            }
        }.value
        guard let encoded, !encoded.isEmpty else {
            throw JobFailure(
                code: "OUTPUT_ENCODE_FAILED",
                message: "The screenshot could not be encoded.",
                retryable: false
            )
        }
        try encoded.write(to: outputURL, options: .atomic)
        guard let written = UIImage(contentsOfFile: outputURL.path), let cgImage = written.cgImage else {
            throw JobFailure(
                code: "OUTPUT_UNREADABLE",
                message: "The screenshot file could not be opened again.",
                retryable: false
            )
        }
        let width = cgImage.width
        let height = cgImage.height
        let heightMatches = exact ? height == expectedHeight : height >= expectedHeight
        guard width == expectedWidth, heightMatches else {
            throw JobFailure(
                code: "OUTPUT_DIMENSION_MISMATCH",
                message: "The \(spec.fullPage ? "full-page " : "")screenshot is \(width)×\(height) px; expected \(expectedWidth)×\(expectedHeight)\(exact ? "" : " or taller").",
                retryable: false
            )
        }
        report(1.0)
        return (width, height)
    }

    /// Captures a tall page in viewport-sized tiles and stitches them, because
    /// a single WKWebView snapshot of a large bitmap comes back blank.
    private func captureFullPage(
        _ webView: WKWebView,
        contentHeight: Int,
        pixelWidth: Int,
        pixelHeight: Int
    ) async throws -> UIImage {
        let scale = spec.scale
        let viewportHeight = spec.height
        let tilePixelHeight = max(1, Int((Double(viewportHeight) * scale).rounded()))
        let maxScroll = max(0, contentHeight - viewportHeight)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue
        guard let context = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: pixelWidth * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw JobFailure(
                code: "SNAPSHOT_FAILED",
                message: "Could not allocate a \(pixelWidth)×\(pixelHeight) full-page bitmap.",
                retryable: true
            )
        }
        context.setFillColor(UIColor.white.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))

        var position = 0
        while position < contentHeight {
            try Task.checkCancellation()
            let scrollY = min(position, maxScroll)
            webView.scrollView.setContentOffset(CGPoint(x: 0, y: CGFloat(scrollY)), animated: false)
            try await Task.sleep(nanoseconds: 120_000_000)
            let snapshot = try await takeSnapshot(webView)
            let tile = normalise(snapshot, width: pixelWidth, height: tilePixelHeight)
            guard let cgTile = tile.cgImage else {
                throw JobFailure(
                    code: "SNAPSHOT_FAILED",
                    message: "A full-page tile produced no image.",
                    retryable: true
                )
            }
            let top = Int((Double(scrollY) * scale).rounded())
            // Core Graphics images have a bottom-left origin.
            let destination = CGRect(
                x: 0,
                y: pixelHeight - top - cgTile.height,
                width: cgTile.width,
                height: cgTile.height
            )
            context.draw(cgTile, in: destination)
            position += viewportHeight
        }
        guard let combined = context.makeImage() else {
            throw JobFailure(
                code: "SNAPSHOT_FAILED",
                message: "The full-page bitmap could not be created.",
                retryable: true
            )
        }
        return UIImage(cgImage: combined)
    }

    /// Scales the image to the exact pixel size the job asked for and gives it
    /// an opaque white background (transparent pages otherwise look black).
    private func normalise(_ image: UIImage, width: Int, height: Int) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(
            size: CGSize(width: width, height: height),
            format: format
        )
        return renderer.image { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            image.draw(in: CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    private func measureDocumentHeight(_ webView: WKWebView) async throws -> Int {
        let script = """
        (function() {
            var body = document.body;
            var root = document.documentElement;
            var height = Math.max(
                body ? body.scrollHeight : 0,
                body ? body.offsetHeight : 0,
                body ? Math.ceil(body.getBoundingClientRect().height) : 0,
                root ? root.scrollHeight : 0,
                root ? root.offsetHeight : 0,
                root ? root.clientHeight : 0,
                window.innerHeight || 0
            );
            return Math.ceil(height);
        })()
        """
        let value = try await webView.evaluateJavaScript(script)
        if let number = value as? NSNumber {
            return max(0, Int(number.doubleValue.rounded(.up)))
        }
        return spec.height
    }

    private func takeSnapshot(_ webView: WKWebView) async throws -> UIImage {
        let configuration = WKSnapshotConfiguration()
        configuration.rect = CGRect(origin: .zero, size: webView.bounds.size)
        configuration.snapshotWidth = NSNumber(value: Double(spec.width) * spec.scale)
        configuration.afterScreenUpdates = true
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UIImage, Error>) in
            webView.takeSnapshot(with: configuration) { image, error in
                if let image {
                    continuation.resume(returning: image)
                } else if let error {
                    continuation.resume(throwing: JobFailure(
                        code: "SNAPSHOT_FAILED",
                        message: "The page could not be captured: \(error.localizedDescription)",
                        retryable: true
                    ))
                } else {
                    continuation.resume(throwing: JobFailure(
                        code: "SNAPSHOT_FAILED",
                        message: "The page produced no image.",
                        retryable: true
                    ))
                }
            }
        }
    }

    private func cleanup() {
        progressObservation?.invalidate()
        progressObservation = nil
        finishLoad(.failure(CancellationError()))
        webView?.navigationDelegate = nil
        webView?.removeFromSuperview()
        webView = nil
        window?.isHidden = true
        window?.rootViewController = nil
        window?.windowScene = nil
        window = nil
        progressHandler = nil
    }

    // MARK: - WKNavigationDelegate

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor [weak self] in
            self?.finishLoad(.success(()))
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let message = WebsiteShotRunner.describeLoadFailure(
                url: self.spec.url,
                error: error,
                stage: "navigation",
                httpStatus: self.lastHTTPStatus
            )
            self.finishLoad(.failure(JobFailure(
                code: "PAGE_LOAD_FAILED",
                message: message,
                retryable: true
            )))
        }
    }

    nonisolated func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let message = WebsiteShotRunner.describeLoadFailure(
                url: self.spec.url,
                error: error,
                stage: "provisional navigation",
                httpStatus: self.lastHTTPStatus
            )
            self.finishLoad(.failure(JobFailure(
                code: "PAGE_LOAD_FAILED",
                message: message,
                retryable: true
            )))
        }
    }

    nonisolated func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let message = "PAGE_LOAD_FAILED while loading \(self.spec.url.absoluteString): the WebKit content process terminated (often memory pressure or a crash)."
            self.finishLoad(.failure(JobFailure(
                code: "PAGE_LOAD_FAILED",
                message: message,
                retryable: true
            )))
        }
    }

    nonisolated func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        let status = (navigationResponse.response as? HTTPURLResponse)?.statusCode
        Task { @MainActor [weak self] in
            self?.lastHTTPStatus = status
        }
        decisionHandler(.allow)
    }

    // MARK: - Helpers

    private func finishLoad(_ result: Result<Void, Error>) {
        guard !loadFinished else { return }
        loadFinished = true
        let pending = loadContinuation
        loadContinuation = nil
        switch result {
        case .success:
            pending?.resume()
        case .failure(let error):
            pending?.resume(throwing: error)
        }
    }

    private func report(_ fraction: Double) {
        progressHandler?(min(1, max(0, fraction)))
    }

    // MARK: - Pure helpers (tested)

    static func attachedScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let active = scenes.first(where: { $0.activationState == .foregroundActive }) {
            return active
        }
        if let inactive = scenes.first(where: { $0.activationState == .foregroundInactive }) {
            return inactive
        }
        return scenes.first(where: { $0.activationState == .background })
    }

    nonisolated static func maxOutputHeightPixels(for spec: WebShotSpec) -> Int {
        let width = max(1, spec.scaledWidth)
        return max(
            spec.scaledHeight,
            min(
                WebsiteShotLimits.maxFullPageHeightPixels,
                WebsiteShotLimits.maxOutputPixels / width
            )
        )
    }

    nonisolated static func maxContentHeight(for spec: WebShotSpec) -> Int {
        let scale = max(0.5, spec.scale)
        return max(
            spec.height,
            Int((Double(maxOutputHeightPixels(for: spec)) / scale).rounded(.down))
        )
    }

    /// Describes a WebKit or URL loading error with the failing URL, stage,
    /// HTTP status and a hint for common causes.
    nonisolated static func describeLoadFailure(
        url: URL,
        error: Error,
        stage: String,
        httpStatus: Int?
    ) -> String {
        let nsError = error as NSError
        var reason = nsError.localizedDescription
        var hint = ""
        if nsError.domain == NSURLErrorDomain {
            reason = "NSURLErrorDomain \(nsError.code): \(nsError.localizedDescription)"
            switch nsError.code {
            case -999:
                hint = "The navigation was cancelled before it finished."
            case -1001:
                hint = "The request timed out; check the URL and the iPhone's local network access."
            case -1003:
                hint = "The host could not be found; check the address and DNS."
            case -1004:
                hint = "The host refused the connection; check that the server is running and reachable from the iPhone."
            case -1005:
                hint = "The connection was lost while loading."
            case -1009:
                hint = "The iPhone reports no network connection."
            case -1022:
                hint = "App Transport Security blocked a plain HTTP request."
            case -1200, -1202:
                hint = "The TLS connection failed."
            default:
                break
            }
        } else if nsError.domain == "WebKitErrorDomain", nsError.code == 102 {
            reason = "WebKitErrorDomain 102: \(nsError.localizedDescription)"
            hint = "WebKit interrupted the frame load (often a replaced navigation or unsupported response)."
        }
        var message = "PAGE_LOAD_FAILED at \(stage) for \(url.absoluteString) — \(reason)"
        if let httpStatus {
            message += " (HTTP \(httpStatus))"
        }
        if !hint.isEmpty {
            message += ". \(hint)"
        }
        return String(message.prefix(1200))
    }

    /// Styles non-HTML documents (JSON, plain text) so they render readable
    /// text on white instead of transparent black.
    static let readableDocumentScript = """
    (function() {
        var type = (document.contentType || '').toLowerCase();
        if (type.indexOf('html') >= 0) return false;
        var root = document.documentElement;
        var body = document.body;
        if (root) {
            root.style.background = '#ffffff';
            root.style.margin = '0';
        }
        if (!body) return false;
        body.style.background = '#ffffff';
        body.style.color = '#111111';
        body.style.margin = '16px';
        body.style.whiteSpace = 'pre-wrap';
        body.style.wordBreak = 'break-word';
        body.style.fontFamily = 'ui-monospace, Menlo, monospace';
        body.style.fontSize = '13px';
        return true;
    })()
    """

    /// True when the image is blank or nearly blank (very low luminance
    /// variance), catching near-black or single-colour error pages.
    nonisolated static func isBlank(_ image: UIImage) -> Bool {
        guard let cgImage = image.cgImage else { return false }
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return true }
        let bytesPerRow = width * 4
        var data = Data(count: bytesPerRow * height)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue
        let drawn: Bool = data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let context = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else { return false }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return false }
        return isNearlyUniformRGBA(data, width: width, height: height)
    }

    nonisolated static func isNearlyUniformRGBA(_ data: Data, width: Int, height: Int) -> Bool {
        let pixels = width * height
        guard pixels > 1 else { return true }
        guard data.count >= pixels * 4 else { return true }
        return data.withUnsafeBytes { raw -> Bool in
            let bytes = raw.bindMemory(to: UInt8.self)
            let step = max(1, pixels / 4_000_000)
            var count = 0.0
            var sum = 0.0
            var sumSquares = 0.0
            var pixel = 0
            var index = 0
            while pixel < pixels {
                let luma = 0.299 * Double(bytes[index])
                    + 0.587 * Double(bytes[index + 1])
                    + 0.114 * Double(bytes[index + 2])
                sum += luma
                sumSquares += luma * luma
                count += 1
                pixel += step
                index += step * 4
            }
            guard count > 0 else { return true }
            let mean = sum / count
            let variance = max(0, sumSquares / count - mean * mean)
            return variance < WebsiteShotLimits.blankVarianceThreshold
        }
    }

    /// True when every pixel in the image has exactly the same RGB colour.
    nonisolated static func isUniformRGBA(_ data: Data, width: Int, height: Int) -> Bool {
        let pixels = width * height
        guard pixels > 1 else { return true }
        guard data.count >= pixels * 4 else { return true }
        return data.withUnsafeBytes { raw -> Bool in
            let bytes = raw.bindMemory(to: UInt8.self)
            let red = bytes[0]
            let green = bytes[1]
            let blue = bytes[2]
            var index = 4
            var remaining = pixels - 1
            while remaining > 0 {
                if bytes[index] != red || bytes[index + 1] != green || bytes[index + 2] != blue {
                    return false
                }
                index += 4
                remaining -= 1
            }
            return true
        }
    }
}
