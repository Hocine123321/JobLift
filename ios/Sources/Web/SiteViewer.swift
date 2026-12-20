import Foundation
import SwiftUI
import UIKit
import WebKit

/// What the ZIP returned by a `view` job records about the session.
struct SiteViewManifest: Codable, Equatable {
    let url: String
    let capturedAt: String
    let shots: [String]
    let count: Int
    let error: String?

    enum CodingKeys: String, CodingKey {
        case url, shots, count, error
        case capturedAt = "captured_at"
    }
}

/// One interactive live-view job: a person browses the page on the iPhone,
/// taps Capture for each screenshot and Done when finished. Nothing is ever
/// captured behind their back; a session with no captures sends a ZIP whose
/// manifest lists zero shots.
@MainActor
final class SiteViewerSession: ObservableObject, Identifiable {
    let id = UUID()
    let url: URL
    let shotsDirectory: URL

    @Published private(set) var shots: [URL] = []
    @Published var isLoading = true
    @Published var loadError: String?
    @Published var capturing = false
    @Published var lastCaptureError: String?

    private weak var webView: WKWebView?
    private var finishContinuation: CheckedContinuation<[URL], Never>?
    private var finished = false

    init(url: URL, shotsDirectory: URL) {
        self.url = url
        self.shotsDirectory = shotsDirectory
    }

    var shotCount: Int { shots.count }

    var shotNames: [String] {
        shots.map { "shots/\($0.lastPathComponent)" }
    }

    func attach(_ webView: WKWebView) {
        self.webView = webView
    }

    func capture() {
        guard !capturing, let webView else { return }
        capturing = true
        lastCaptureError = nil
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = true
        webView.takeSnapshot(with: configuration) { [weak self] image, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.capturing = false }
                guard let image else {
                    self.lastCaptureError = error?.localizedDescription ?? "The page could not be captured."
                    return
                }
                do {
                    try self.store(image)
                    self.lastCaptureError = nil
                } catch {
                    self.lastCaptureError = error.localizedDescription
                }
            }
        }
    }

    private func store(_ image: UIImage) throws {
        guard let data = image.pngData() else {
            throw NSError(
                domain: "JobLift",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "The screenshot could not be encoded as PNG."]
            )
        }
        try FileManager.default.createDirectory(at: shotsDirectory, withIntermediateDirectories: true)
        let name = String(format: "%03d.png", shots.count + 1)
        let fileURL = shotsDirectory.appendingPathComponent(name)
        try data.write(to: fileURL, options: .atomic)
        shots.append(fileURL)
    }

    func finish() {
        guard !finished else { return }
        finished = true
        let pending = finishContinuation
        finishContinuation = nil
        pending?.resume(returning: shots)
    }

    /// Resolves when Done is tapped or the running job task is cancelled.
    func waitForFinish() async -> [URL] {
        if finished { return shots }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<[URL], Never>) in
                if finished {
                    continuation.resume(returning: shots)
                } else {
                    finishContinuation = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finish()
            }
        }
    }

    func makeManifest() -> SiteViewManifest {
        SiteViewManifest(
            url: url.absoluteString,
            capturedAt: LocalSiteServer.timestamp(),
            shots: shotNames,
            count: shots.count,
            error: loadError
        )
    }
}

struct SiteViewerView: View {
    @ObservedObject var session: SiteViewerSession

    var body: some View {
        VStack(spacing: 0) {
            header
            if let captureError = session.lastCaptureError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Theme.warning)
                    Text(captureError)
                        .font(Theme.sans(11))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Theme.warning.opacity(0.08))
                .overlay(alignment: .bottom) { Hairline() }
            }
            ZStack {
                SiteWebView(session: session)
                if session.isLoading {
                    VStack(spacing: 10) {
                        ProgressView()
                            .tint(Theme.accent)
                        Text("Opening \(session.url.host ?? "page")…")
                            .font(Theme.sans(12))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .padding(18)
                    .background(Theme.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.cornerMedium, style: .continuous)
                            .stroke(Theme.border, lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: Theme.cornerMedium, style: .continuous))
                }
                if let error = session.loadError, !session.isLoading {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(Theme.warning)
                        Text("The page did not finish loading.")
                            .font(Theme.sans(13, weight: .medium))
                            .foregroundStyle(Theme.textPrimary)
                        Text(error)
                            .font(Theme.sans(11))
                            .foregroundStyle(Theme.textSecondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(4)
                        Text("You can still tap Capture or Done.")
                            .font(Theme.sans(10))
                            .foregroundStyle(Theme.textTertiary)
                    }
                    .padding(16)
                    .frame(maxWidth: 300)
                    .background(Theme.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.cornerMedium, style: .continuous)
                            .stroke(Theme.border, lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: Theme.cornerMedium, style: .continuous))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            bottomBar
        }
        .background(Theme.background.ignoresSafeArea())
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Live view")
                    .font(Theme.sans(14, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                Text(session.url.absoluteString)
                    .font(Theme.mono(10))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 6)
            Text("\(session.shotCount) \(session.shotCount == 1 ? "shot" : "shots")")
                .font(Theme.mono(11, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
            Button("Done") {
                session.finish()
            }
            .font(Theme.sans(13, weight: .semibold))
            .foregroundStyle(Theme.accent)
            .padding(.horizontal, 6)
            .frame(minHeight: 34)
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Theme.surface)
        .overlay(alignment: .bottom) { Hairline() }
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            Button {
                session.capture()
            } label: {
                Label(session.capturing ? "Capturing…" : "Capture", systemImage: "camera")
                    .labelStyle(.titleAndIcon)
                    .font(Theme.sans(14, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .foregroundStyle(Theme.onAccent)
                    .background(Theme.accent)
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(session.capturing)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .background(Theme.surface)
        .overlay(alignment: .top) { Hairline() }
    }
}

struct SiteWebView: UIViewRepresentable {
    let session: SiteViewerSession

    func makeCoordinator() -> Coordinator {
        Coordinator(session: session)
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.isOpaque = false
        webView.backgroundColor = .clear
        session.attach(webView)
        webView.load(URLRequest(
            url: session.url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 30
        ))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        private let session: SiteViewerSession

        init(session: SiteViewerSession) {
            self.session = session
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            Task { @MainActor in
                session.isLoading = true
                session.loadError = nil
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { @MainActor in
                session.isLoading = false
                session.loadError = nil
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            Task { @MainActor in
                session.isLoading = false
                session.loadError = error.localizedDescription
            }
        }

        func webView(
            _ webView: WKWebView,
            didFailProvisionalNavigation navigation: WKNavigation!,
            withError error: Error
        ) {
            Task { @MainActor in
                session.isLoading = false
                session.loadError = error.localizedDescription
            }
        }
    }
}
