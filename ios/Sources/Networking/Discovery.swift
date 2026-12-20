import Foundation
import Network
import Combine

/// Bonjour discovery for `_rendernode._tcp` services. The PC server advertises
/// its LAN address and port in the TXT record, so a discovered PC can be used
/// immediately without a separate mDNS resolve step.
@MainActor
final class DiscoveryService: ObservableObject {
    @Published private(set) var servers: [DiscoveredServer] = []
    @Published private(set) var isBrowsing = false
    @Published private(set) var statusMessage = "Not searching"

    private var browser: NWBrowser?
    private var discovered: [String: DiscoveredServer] = [:]

    init() {}

    deinit {
        browser?.cancel()
    }

    func start() {
        stop()
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        let browser = NWBrowser(
            for: .bonjour(type: "_rendernode._tcp", domain: "local."),
            using: parameters
        )
        self.browser = browser
        isBrowsing = true
        statusMessage = "Searching the local network…"

        browser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch state {
                case .ready:
                    self.statusMessage = "Searching the local network…"
                case .waiting(let error):
                    self.statusMessage = "Discovery paused: \(error.localizedDescription)"
                case .failed(let error):
                    self.isBrowsing = false
                    self.statusMessage = "Discovery failed: \(error.localizedDescription)"
                case .cancelled:
                    self.isBrowsing = false
                default:
                    break
                }
            }
        }

        browser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor [weak self] in
                self?.handle(results)
            }
        }
        browser.start(queue: .main)
    }

    func stop() {
        browser?.cancel()
        browser = nil
        isBrowsing = false
    }

    func clear() {
        discovered.removeAll()
        servers = []
    }

    private func handle(_ results: Set<NWBrowser.Result>) {
        var next: [String: DiscoveredServer] = [:]
        for result in results {
            guard case .bonjour(let txtRecord) = result.metadata else { continue }
            let txt = txtRecord.dictionary
            guard let ip = txt["ip"], !ip.isEmpty,
                  let portText = txt["port"], let port = Int(portText),
                  (1...65535).contains(port),
                  let url = URL(string: "http://\(ip):\(port)") else {
                continue
            }
            let id = txt["sid"] ?? "\(ip):\(port)"
            let name = (txt["name"]?.isEmpty == false ? txt["name"]! : "RenderNode on \(ip)")
            next[id] = DiscoveredServer(
                id: id,
                name: name,
                url: url,
                host: ip,
                port: port,
                version: txt["version"],
                source: "Bonjour"
            )
        }
        discovered = next
        servers = next.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        if isBrowsing {
            statusMessage = servers.isEmpty ? "No PCs found yet" : "\(servers.count) PC\(servers.count == 1 ? "" : "s") found"
        }
    }
}
