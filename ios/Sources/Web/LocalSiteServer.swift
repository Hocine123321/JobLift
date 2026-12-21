import Foundation
import Network
import Darwin

enum SiteServerError: LocalizedError {
    case timedOut
    case noPort
    case invalidAddress

    var errorDescription: String? {
        switch self {
        case .timedOut: return "The local site server did not start in time."
        case .noPort: return "The local site server did not report a port."
        case .invalidAddress: return "The local site server could not build its LAN address."
        }
    }
}

struct AccessLogEntry: Codable, Equatable {
    let at: String
    let method: String
    let path: String
    let status: Int
    let bytes: Int64
}

struct SiteAccessLog: Codable, Equatable {
    let servedUrl: String
    let index: String
    let startedAt: String
    let stoppedAt: String
    let durationSeconds: Double
    let requestCount: Int
    let requests: [AccessLogEntry]

    enum CodingKeys: String, CodingKey {
        case servedUrl = "served_url"
        case index
        case startedAt = "started_at"
        case stoppedAt = "stopped_at"
        case durationSeconds = "duration_seconds"
        case requestCount = "request_count"
        case requests
    }
}

/// A tiny read-only LAN HTTP server for an extracted site archive.
///
/// It uses Network.framework directly (no dependencies) and only answers GET
/// and HEAD for plain files beneath the extracted folder. Every request is
/// recorded with its real status for the access log that is returned to the PC.
final class LocalSiteServer: @unchecked Sendable {
    static let maxRequestBytes = 16 * 1024

    let root: URL
    let index: String
    let token: String?

    private let queue = DispatchQueue(label: "app.joblift.site-server")
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var entries: [AccessLogEntry] = []
    private let stateLock = NSLock()
    private var failure: String?

    init(root: URL, index: String, token: String? = nil) {
        self.root = root.standardizedFileURL
        self.index = index
        self.token = token
    }

    var failureDescription: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return failure
    }

    // MARK: - Lifecycle

    func start(port: UInt16?) async throws -> URL {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let listener: NWListener
        do {
            if let port, let endpointPort = NWEndpoint.Port(rawValue: port) {
                listener = try NWListener(using: parameters, on: endpointPort)
            } else {
                listener = try NWListener(using: parameters)
            }
        } catch {
            throw error
        }
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        let boundPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let once = ResumeOnce(continuation)
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if let value = listener.port?.rawValue {
                        once.resume(returning: value)
                    } else {
                        once.resume(throwing: SiteServerError.noPort)
                    }
                case .failed(let error):
                    once.resume(throwing: error)
                    self?.recordFailure(error)
                case .cancelled:
                    once.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            listener.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 8.0) {
                once.resume(throwing: SiteServerError.timedOut)
            }
        }
        let host = LocalSiteServer.lanAddress() ?? "127.0.0.1"
        let path = token.map { "/\($0)/" } ?? "/"
        guard let url = URL(string: "http://\(host):\(boundPort)\(path)") else {
            throw SiteServerError.invalidAddress
        }
        return url
    }

    func stop() {
        queue.sync {
            listener?.stateUpdateHandler = nil
            listener?.newConnectionHandler = nil
            listener?.cancel()
            listener = nil
            for connection in connections.values {
                connection.cancel()
            }
            connections.removeAll()
        }
    }

    func accessLogData(servedURL: URL, startedAt: Date, stoppedAt: Date) throws -> Data {
        let captured: [AccessLogEntry] = queue.sync { entries }
        let log = SiteAccessLog(
            servedUrl: servedURL.absoluteString,
            index: index,
            startedAt: LocalSiteServer.timestamp(startedAt),
            stoppedAt: LocalSiteServer.timestamp(stoppedAt),
            durationSeconds: max(0, stoppedAt.timeIntervalSince(startedAt)),
            requestCount: captured.count,
            requests: captured
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(log)
    }

    // MARK: - Connections

    private func accept(_ connection: NWConnection) {
        connections[ObjectIdentifier(connection)] = connection
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func close(_ connection: NWConnection) {
        connections.removeValue(forKey: ObjectIdentifier(connection))
        connection.cancel()
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.maxRequestBytes) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data {
                buffer.append(data)
            }
            if let range = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
                self.handle(head: head, connection: connection)
                return
            }
            if buffer.count > Self.maxRequestBytes {
                self.sendBody(
                    connection,
                    status: 431,
                    reason: "Request Header Fields Too Large",
                    body: Data("Request header too large.\n".utf8),
                    contentType: "text/plain; charset=utf-8",
                    method: "GET",
                    path: "/"
                )
                return
            }
            if isComplete || error != nil {
                self.close(connection)
                return
            }
            self.receive(connection, buffer: buffer)
        }
    }

    private func handle(head: Data, connection: NWConnection) {
        let text = String(data: head, encoding: .utf8) ?? String(data: head, encoding: .isoLatin1) ?? ""
        let requestLine = text.components(separatedBy: "\r\n").first ?? ""
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            sendBody(
                connection,
                status: 400,
                reason: "Bad Request",
                body: Data("Bad request.\n".utf8),
                contentType: "text/plain; charset=utf-8",
                method: "GET",
                path: "/"
            )
            return
        }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        guard method == "GET" || method == "HEAD" else {
            sendBody(
                connection,
                status: 405,
                reason: "Method Not Allowed",
                body: Data("Only GET and HEAD are supported.\n".utf8),
                contentType: "text/plain; charset=utf-8",
                method: method,
                path: LocalSiteServer.loggedPath(rawTarget: rawTarget, token: token),
                extraHeaders: ["Allow: GET, HEAD"]
            )
            return
        }
        let rawPath = rawTarget.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map(String.init) ?? "/"
        guard let decoded = rawPath.removingPercentEncoding,
              decoded.hasPrefix("/"),
              !decoded.contains("\0"),
              !decoded.contains("\\") else {
            sendBody(
                connection,
                status: 400,
                reason: "Bad Request",
                body: Data("Bad request path.\n".utf8),
                contentType: "text/plain; charset=utf-8",
                method: method,
                path: LocalSiteServer.loggedPath(rawTarget: rawTarget, token: token)
            )
            return
        }
        var requestPath = decoded
        if let token {
            let prefix = "/\(token)/"
            guard decoded.hasPrefix(prefix) else {
                sendBody(
                    connection,
                    status: 401,
                    reason: "Unauthorized",
                    body: Data("A valid access token is required.\n".utf8),
                    contentType: "text/plain; charset=utf-8",
                    method: method,
                    path: "/"
                )
                return
            }
            requestPath = "/" + String(decoded.dropFirst(prefix.count))
        }
        var safeParts: [String] = []
        for component in requestPath.split(separator: "/", omittingEmptySubsequences: false) {
            if component.isEmpty || component == "." {
                continue
            }
            if component == ".." {
                sendBody(
                    connection,
                    status: 400,
                    reason: "Bad Request",
                    body: Data("Bad request path.\n".utf8),
                    contentType: "text/plain; charset=utf-8",
                    method: method,
                    path: requestPath
                )
                return
            }
            safeParts.append(String(component))
        }
        let relative = safeParts.isEmpty ? index : safeParts.joined(separator: "/")
        var candidate = root.appendingPathComponent(relative).standardizedFileURL
        var isDirectory: ObjCBool = false
        var exists = FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory)
        if exists && isDirectory.boolValue {
            candidate = candidate.appendingPathComponent(index).standardizedFileURL
            exists = FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory)
        }
        guard candidate.path.hasPrefix(root.path + "/"),
              exists,
              !isDirectory.boolValue,
              let handle = try? FileHandle(forReadingFrom: candidate) else {
            sendBody(
                connection,
                status: 404,
                reason: "Not Found",
                body: Data("Not found.\n".utf8),
                contentType: "text/plain; charset=utf-8",
                method: method,
                path: requestPath
            )
            return
        }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: 0)
        let headText = responseHead(
            status: 200,
            reason: "OK",
            contentType: LocalSiteServer.mimeType(forPath: candidate.path),
            length: size
        )
        entries.append(
            AccessLogEntry(
                at: LocalSiteServer.timestamp(),
                method: method,
                path: requestPath,
                status: 200,
                bytes: method == "HEAD" ? 0 : Int64(size)
            )
        )
        connection.send(content: Data(headText.utf8), completion: .contentProcessed { [weak self] error in
            guard let self else {
                try? handle.close()
                return
            }
            if error != nil || method == "HEAD" || size == 0 {
                try? handle.close()
                self.close(connection)
                return
            }
            self.pump(connection, handle: handle, remaining: size)
        })
    }

    private func pump(_ connection: NWConnection, handle: FileHandle, remaining: UInt64) {
        if remaining == 0 {
            try? handle.close()
            close(connection)
            return
        }
        let want = Int(min(UInt64(256 * 1024), remaining))
        guard let chunk = try? handle.read(upToCount: want), !chunk.isEmpty else {
            try? handle.close()
            close(connection)
            return
        }
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            guard let self else {
                try? handle.close()
                return
            }
            if error != nil {
                try? handle.close()
                self.close(connection)
                return
            }
            self.pump(connection, handle: handle, remaining: remaining - UInt64(chunk.count))
        })
    }

    private func sendBody(
        _ connection: NWConnection,
        status: Int,
        reason: String,
        body: Data,
        contentType: String,
        method: String,
        path: String,
        extraHeaders: [String] = []
    ) {
        entries.append(
            AccessLogEntry(
                at: LocalSiteServer.timestamp(),
                method: method,
                path: path,
                status: status,
                bytes: method == "HEAD" ? 0 : Int64(body.count)
            )
        )
        let head = responseHead(
            status: status,
            reason: reason,
            contentType: contentType,
            length: UInt64(body.count),
            extra: extraHeaders
        )
        var response = Data(head.utf8)
        if method != "HEAD" {
            response.append(body)
        }
        connection.send(content: response, completion: .contentProcessed { [weak self] _ in
            self?.close(connection)
        })
    }

    private func responseHead(
        status: Int,
        reason: String,
        contentType: String?,
        length: UInt64,
        extra: [String] = []
    ) -> String {
        var lines = [
            "HTTP/1.1 \(status) \(reason)",
            "Connection: close",
            "Cache-Control: no-store",
            "Content-Length: \(length)",
        ]
        if let contentType {
            lines.append("Content-Type: \(contentType)")
        }
        lines.append(contentsOf: extra)
        return lines.joined(separator: "\r\n") + "\r\n\r\n"
    }

    private func recordFailure(_ error: Error) {
        stateLock.lock()
        if failure == nil {
            failure = error.localizedDescription
        }
        stateLock.unlock()
    }

    // MARK: - Helpers

    /// The path recorded in the access log: no query string and no serve
    /// token. Unauthenticated or unparsable targets log as "/".
    static func loggedPath(rawTarget: String, token: String?) -> String {
        let rawPath = rawTarget
            .split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map(String.init) ?? "/"
        guard let decoded = rawPath.removingPercentEncoding, decoded.hasPrefix("/") else {
            return "/"
        }
        guard let token else { return decoded }
        let prefix = "/\(token)/"
        guard decoded.hasPrefix(prefix) else { return "/" }
        return "/" + String(decoded.dropFirst(prefix.count))
    }

    static func timestamp(_ date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    static func mimeType(forPath path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json", "map": return "application/json"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "svg": return "image/svg+xml"
        case "ico": return "image/x-icon"
        case "wasm": return "application/wasm"
        case "glb": return "model/gltf-binary"
        case "gltf": return "model/gltf+json"
        case "ktx2": return "image/ktx2"
        case "txt", "md": return "text/plain; charset=utf-8"
        case "xml": return "application/xml"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "mp3": return "audio/mpeg"
        case "mp4": return "video/mp4"
        case "webm": return "video/webm"
        case "ogg": return "audio/ogg"
        case "wav": return "audio/wav"
        default: return "application/octet-stream"
        }
    }

    /// First non-loopback IPv4 address, preferring Wi-Fi (en0).
    static func lanAddress() -> String? {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return nil }
        defer { freeifaddrs(pointer) }
        var candidates: [(name: String, ip: String)] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let item = cursor {
            defer { cursor = item.pointee.ifa_next }
            let flags = Int32(item.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            guard let address = item.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                address,
                socklen_t(address.pointee.sa_len),
                &host,
                socklen_t(host.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }
            let ip = String(cString: host)
            if ip.isEmpty || ip.hasPrefix("169.254.") { continue }
            candidates.append((String(cString: item.pointee.ifa_name), ip))
        }
        if let wifi = candidates.first(where: { $0.name == "en0" }) {
            return wifi.ip
        }
        if let ethernet = candidates.first(where: { $0.name.hasPrefix("en") }) {
            return ethernet.ip
        }
        return candidates.first?.ip
    }
}

private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<UInt16, Error>?

    init(_ continuation: CheckedContinuation<UInt16, Error>) {
        self.continuation = continuation
    }

    func resume(returning value: UInt16) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(throwing: error)
    }
}
