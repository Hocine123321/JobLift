import Foundation
import UIKit
import WebKit

/// Captures one screenshot of a web page with WKWebView.
///
/// WKWebView throttles timers and rendering when it is detached or off screen,
/// so the web view lives in a real UIWindow attached to the foreground scene
/// for the whole capture. Loading, waiting and snapshotting therefore only work
/// while JobLift is in the foreground; otherwise the job is failed honestly
/// with `APP_BACKGROUNDED`.
@MainActor
final class WebsiteShotRunner: NSObject, WKNavigationDelegate {
    private let spec: WebShotSpec
    private var window: UIWindow?
    private var webView: WKWebView?
    private var progressObservation: NSKeyValueObservation?
    private var loadContinuation: CheckedContinuation<Void, Error>?
    private var loadFinished = false
    private var progressHandler: ((Double) -> Void)?

    init(spec: WebShotSpec) {
        self.spec = spec
        super.init()
    }

    /// Loads the page, waits `wait_ms`, captures and writes the image to
    /// `outputURL`. Returns the pixel dimensions of the written image.
    func capture(to outputURL: URL, progress: @escaping (Double) -> Void) async throws -> (width: Int, height: Int) {
        progressHandler = progress
        defer { cleanup() }
        guard let scene = WebsiteShotRunner.foregroundScene() else {
            throw JobFailure(
                code: "APP_BACKGROUNDED",
                message: "Web screenshots need JobLift in the foreground.",
                retryable: true
            )
        }

        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.websiteDataStore = .nonPersistent()
        let frame = CGRect(x: 0, y: 0, width: CGFloat(spec.width), height: CGFloat(spec.height))
        let webView = WKWebView(frame: frame, configuration: configuration)
        webView.navigationDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = false
        webView.allowsBackForwardNavigationGestures = false
        self.webView = webView

        let window = UIWindow(windowScene: scene)
        window.frame = frame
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
                self?.report(0.5 * min(1, max(0, value)))
            }
        }
        report(0.02)
        try Task.checkCancellation()

        let timeout = max(20.0, Double(spec.waitMilliseconds) / 1000.0 + 20.0)
        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.finishLoad(.failure(JobFailure(
                code: "PAGE_LOAD_TIMEOUT",
                message: "The page did not finish loading in time.",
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
                        url: spec.url,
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
        report(0.55)

        if spec.waitMilliseconds > 0 {
            try await Task.sleep(nanoseconds: UInt64(spec.waitMilliseconds) * 1_000_000)
        }
        try Task.checkCancellation()
        report(0.65)

        if spec.fullPage {
            let measured = try await measureDocumentHeight(webView)
            let height = max(spec.height, min(WebShotSpec.maxFullPageHeight, measured))
            let fullFrame = CGRect(x: 0, y: 0, width: CGFloat(spec.width), height: CGFloat(height))
            webView.frame = fullFrame
            window.frame = fullFrame
            try await Task.sleep(nanoseconds: 350_000_000)
            try Task.checkCancellation()
        }
        report(0.75)

        let snapshot = try await takeSnapshot(webView)
        report(0.82)
        let pixelWidth = spec.scaledWidth
        let pixelHeight: Int
        if spec.fullPage {
            let aspect = max(1.0, Double(snapshot.size.height) / max(1.0, Double(snapshot.size.width)))
            pixelHeight = max(1, Int((Double(pixelWidth) * aspect).rounded()))
        } else {
            pixelHeight = spec.scaledHeight
        }
        let image = normalise(snapshot, width: pixelWidth, height: pixelHeight)
        report(0.88)

        let blank = await Task.detached(priority: .userInitiated) {
            WebsiteShotRunner.isBlank(image)
        }.value
        if blank {
            throw JobFailure(
                code: "SHOT_BLANK",
                message: "The page rendered a single blank colour.",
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
        guard let written = UIImage(contentsOfFile: outputURL.path), written.cgImage != nil else {
            throw JobFailure(
                code: "OUTPUT_UNREADABLE",
                message: "The screenshot file could not be opened again.",
                retryable: false
            )
        }
        report(1.0)
        return (pixelWidth, pixelHeight)
    }

    /// Scales the snapshot to the exact pixel size the job asked for, so the
    /// returned image is deterministic regardless of the screen scale.
    private func normalise(_ image: UIImage, width: Int, height: Int) -> UIImage {
        if image.scale == 1,
           Int(image.size.width.rounded()) == width,
           Int(image.size.height.rounded()) == height {
            return image
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = spec.format == .jpeg
        let renderer = UIGraphicsImageRenderer(
            size: CGSize(width: width, height: height),
            format: format
        )
        return renderer.image { context in
            if format.opaque {
                UIColor.white.setFill()
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            }
            image.draw(in: CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    // MARK: - WKNavigationDelegate

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor [weak self] in
            self?.finishLoad(.success(()))
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let message = error.localizedDescription
        Task { @MainActor [weak self] in
            self?.finishLoad(.failure(JobFailure(
                code: "PAGE_LOAD_FAILED",
                message: "The page could not be loaded: \(message)",
                retryable: true
            )))
        }
    }

    nonisolated func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        let message = error.localizedDescription
        Task { @MainActor [weak self] in
            self?.finishLoad(.failure(JobFailure(
                code: "PAGE_LOAD_FAILED",
                message: "The page could not be loaded: \(message)",
                retryable: true
            )))
        }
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

    private func measureDocumentHeight(_ webView: WKWebView) async throws -> Int {
        let script = """
        (function() {
            var body = document.body;
            var root = document.documentElement;
            var height = Math.max(
                body ? body.scrollHeight : 0,
                body ? body.offsetHeight : 0,
                root ? root.scrollHeight : 0,
                root ? root.offsetHeight : 0,
                root ? root.clientHeight : 0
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

    // MARK: - Pure helpers (tested)

    static func foregroundScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let active = scenes.first(where: { $0.activationState == .foregroundActive }) {
            return active
        }
        return scenes.first(where: { $0.activationState == .foregroundInactive })
    }

    /// True when every pixel in the image has the same RGB colour.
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
        return isUniformRGBA(data, width: width, height: height)
    }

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
