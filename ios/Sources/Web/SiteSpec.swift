import Foundation

/// The non-video job kinds the PC can lease to this iPhone: a web screenshot,
/// a temporary LAN file server and a person-driven page viewer.
enum WebJobKind: String, CaseIterable {
    case webShot = "web_shot"
    case serve
    case view

    var title: String {
        switch self {
        case .webShot: return "Web screenshot"
        case .serve: return "Local site server"
        case .view: return "Live view"
        }
    }

    var shortTitle: String {
        switch self {
        case .webShot: return "Screenshot"
        case .serve: return "Serve site"
        case .view: return "Live view"
        }
    }

    var symbol: String {
        switch self {
        case .webShot: return "camera.viewfinder"
        case .serve: return "server.rack"
        case .view: return "eye"
        }
    }

    /// Human stage line for cards and the Live Activity.
    func statusLine(stage: String, servedUrl: String?) -> String {
        switch self {
        case .webShot:
            switch stage {
            case "loading": return "Loading page"
            case "capturing": return "Capturing page"
            case "verifying": return "Checking image"
            case "uploading": return "Uploading image"
            default: return title
            }
        case .serve:
            if let servedUrl, !servedUrl.isEmpty { return servedUrl }
            switch stage {
            case "downloading": return "Receiving site archive"
            case "validating": return "Unpacking site"
            case "serving": return "Starting server"
            case "verifying": return "Writing access log"
            case "uploading": return "Uploading access log"
            default: return title
            }
        case .view:
            switch stage {
            case "loading": return "Opening page"
            case "viewing": return "Waiting for captures"
            case "verifying": return "Packing screenshots"
            case "uploading": return "Uploading ZIP"
            default: return title
            }
        }
    }
}

extension LeaseJob {
    var webKind: WebJobKind? { WebJobKind(rawValue: jobType) }
    var isWebJob: Bool { webKind != nil }

    /// Output kind, falling back to the job type when an older server omits it.
    var outputKindValue: String {
        if let outputKind, !outputKind.isEmpty { return outputKind }
        switch webKind {
        case .webShot:
            return (spec?["format"]?.stringValue ?? "png") == "jpeg" ? "jpeg" : "png"
        case .serve:
            return "json"
        case .view:
            return "zip"
        case .none:
            return "mp4"
        }
    }
}

extension JobSummary {
    var webKind: WebJobKind? { jobType.flatMap(WebJobKind.init(rawValue:)) }
    var isWebJob: Bool { webKind != nil }

    var outputKindValue: String {
        if let outputKind, !outputKind.isEmpty { return outputKind }
        switch webKind {
        case .webShot:
            return (spec?["format"]?.stringValue ?? "png") == "jpeg" ? "jpeg" : "png"
        case .serve:
            return "json"
        case .view:
            return "zip"
        case .none:
            return "mp4"
        }
    }
}

/// Validation shared by the web job specs. The PC rejects contradictory specs
/// before queueing; the iPhone validates again so it never runs something it
/// cannot do correctly.
enum SiteSpecValidation {
    static func cleanURL(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw JobFailure(code: "INVALID_URL", message: "The URL is empty.", retryable: false)
        }
        guard trimmed.count <= 2048 else {
            throw JobFailure(
                code: "INVALID_URL",
                message: "The URL is longer than 2048 characters.",
                retryable: false
            )
        }
        if trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            throw JobFailure(code: "INVALID_URL", message: "The URL contains control characters.", retryable: false)
        }
        if trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
            throw JobFailure(code: "INVALID_URL", message: "The URL contains whitespace.", retryable: false)
        }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              let url = components.url else {
            throw JobFailure(
                code: "INVALID_URL",
                message: "The URL must be an http:// or https:// address with a host.",
                retryable: false
            )
        }
        return url
    }

    static func intValue(
        _ value: JSONValue?,
        default fallback: Int,
        name: String,
        range: ClosedRange<Int>
    ) throws -> Int {
        guard let value else { return fallback }
        guard let number = value.numberValue, number.isFinite, number.rounded() == number else {
            throw JobFailure(code: "INVALID_JOB", message: "spec.\(name) must be an integer.", retryable: false)
        }
        // Double(Int.max) rounds up to 2^63, which Int(_:) cannot hold.
        guard number >= Double(Int.min), number < Double(Int.max) else {
            throw JobFailure(code: "INVALID_JOB", message: "spec.\(name) is out of range.", retryable: false)
        }
        let integer = Int(number)
        guard range.contains(integer) else {
            throw JobFailure(
                code: "INVALID_JOB",
                message: "spec.\(name) must be between \(range.lowerBound) and \(range.upperBound).",
                retryable: false
            )
        }
        return integer
    }

    static func scaleValue(_ value: JSONValue?) throws -> Double {
        guard let value else { return 1.0 }
        guard let number = value.numberValue, number.isFinite else {
            throw JobFailure(code: "INVALID_JOB", message: "spec.scale must be a number.", retryable: false)
        }
        guard number >= 1.0, number <= 3.0 else {
            throw JobFailure(code: "INVALID_JOB", message: "spec.scale must be between 1 and 3.", retryable: false)
        }
        return number
    }

    static func boolValue(_ value: JSONValue?, default fallback: Bool, name: String) throws -> Bool {
        guard let value else { return fallback }
        guard let flag = value.boolValue else {
            throw JobFailure(code: "INVALID_JOB", message: "spec.\(name) must be a boolean.", retryable: false)
        }
        return flag
    }

    static func stringValue(_ value: JSONValue?, default fallback: String, name: String) throws -> String {
        guard let value else { return fallback }
        guard let text = value.stringValue else {
            throw JobFailure(code: "INVALID_JOB", message: "spec.\(name) must be a string.", retryable: false)
        }
        return text
    }

    /// A safe relative path inside a site archive: no absolute paths, drive
    /// prefixes, backslashes, empty, `.` or `..` components.
    static func relativePath(_ raw: String, name: String) throws -> String {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.count <= 255 else {
            throw JobFailure(
                code: "INVALID_JOB",
                message: "spec.\(name) must be a relative path of at most 255 characters.",
                retryable: false
            )
        }
        if cleaned.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            throw JobFailure(code: "INVALID_JOB", message: "spec.\(name) contains control characters.", retryable: false)
        }
        if cleaned.contains("\\") || cleaned.hasPrefix("/") {
            throw JobFailure(
                code: "INVALID_JOB",
                message: "spec.\(name) must be relative and must not contain backslashes.",
                retryable: false
            )
        }
        let characters = Array(cleaned)
        if characters.count >= 2, characters[1] == ":" {
            throw JobFailure(code: "INVALID_JOB", message: "spec.\(name) must not have a drive prefix.", retryable: false)
        }
        for part in cleaned.split(separator: "/", omittingEmptySubsequences: false) {
            if part.isEmpty || part == "." || part == ".." {
                throw JobFailure(
                    code: "INVALID_JOB",
                    message: "spec.\(name) must not contain empty, '.' or '..' components.",
                    retryable: false
                )
            }
        }
        return cleaned
    }

    static func requiredString(_ value: JSONValue?, name: String) throws -> String {
        guard let text = value?.stringValue else {
            throw JobFailure(code: "INVALID_JOB", message: "spec.\(name) must be a string.", retryable: false)
        }
        return text
    }

    static func selectorValue(_ value: JSONValue?, name: String) throws -> String {
        let text = try requiredString(value, name: name)
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.count <= 1024, !cleaned.contains("\0") else {
            throw JobFailure(
                code: "INVALID_JOB",
                message: "spec.\(name) must be 1 to 1024 characters without NUL bytes.",
                retryable: false
            )
        }
        return cleaned
    }

    static func tokenValue(_ value: JSONValue?, name: String) throws -> String? {
        guard let value else { return nil }
        guard let text = value.stringValue,
              text.range(of: #"^[A-Za-z0-9_-]{8,64}$"#, options: .regularExpression) != nil else {
            throw JobFailure(
                code: "INVALID_JOB",
                message: "spec.\(name) must be 8 to 64 characters of letters, digits, _ or -.",
                retryable: false
            )
        }
        return text
    }

    static func actionsValue(_ value: JSONValue?) throws -> [WebAction] {
        guard let value else { return [] }
        guard let items = value.arrayValue else {
            throw JobFailure(code: "INVALID_JOB", message: "spec.actions must be a list.", retryable: false)
        }
        guard items.count <= 50 else {
            throw JobFailure(
                code: "INVALID_JOB",
                message: "spec.actions can contain at most 50 steps.",
                retryable: false
            )
        }
        var actions: [WebAction] = []
        for (index, item) in items.enumerated() {
            guard let object = item.objectValue else {
                throw JobFailure(
                    code: "INVALID_JOB",
                    message: "spec.actions[\(index)] must be an object.",
                    retryable: false
                )
            }
            guard let typeText = object["type"]?.stringValue,
                  let kind = WebActionKind(rawValue: typeText) else {
                throw JobFailure(
                    code: "INVALID_JOB",
                    message: "spec.actions[\(index)].type must be wait, wait_for_selector, click, type, scroll or eval.",
                    retryable: false
                )
            }
            let allowed: Set<String>
            switch kind {
            case .wait: allowed = ["type", "ms"]
            case .waitForSelector: allowed = ["type", "selector", "timeout_ms"]
            case .click: allowed = ["type", "selector"]
            case .type: allowed = ["type", "selector", "text"]
            case .scroll: allowed = ["type", "x", "y"]
            case .eval: allowed = ["type", "script"]
            }
            let unknown = object.keys.filter { !allowed.contains($0) }.sorted()
            guard unknown.isEmpty else {
                throw JobFailure(
                    code: "INVALID_JOB",
                    message: "unknown spec.actions[\(index)] key(s): \(unknown.joined(separator: ", ")).",
                    retryable: false
                )
            }
            switch kind {
            case .wait:
                guard object["ms"] != nil else {
                    throw JobFailure(
                        code: "INVALID_JOB",
                        message: "spec.actions[\(index)].ms must be an integer.",
                        retryable: false
                    )
                }
                let ms = try intValue(
                    object["ms"], default: 0, name: "actions[\(index)].ms", range: 0...60_000
                )
                actions.append(WebAction(
                    kind: kind, selector: nil, milliseconds: ms, timeoutMilliseconds: nil,
                    text: nil, x: nil, y: nil, script: nil
                ))
            case .waitForSelector:
                let selector = try selectorValue(object["selector"], name: "actions[\(index)].selector")
                let timeout = try intValue(
                    object["timeout_ms"], default: 5000,
                    name: "actions[\(index)].timeout_ms", range: 1...30_000
                )
                actions.append(WebAction(
                    kind: kind, selector: selector, milliseconds: nil, timeoutMilliseconds: timeout,
                    text: nil, x: nil, y: nil, script: nil
                ))
            case .click:
                let selector = try selectorValue(object["selector"], name: "actions[\(index)].selector")
                actions.append(WebAction(
                    kind: kind, selector: selector, milliseconds: nil, timeoutMilliseconds: nil,
                    text: nil, x: nil, y: nil, script: nil
                ))
            case .type:
                let selector = try selectorValue(object["selector"], name: "actions[\(index)].selector")
                let text = try requiredString(object["text"], name: "actions[\(index)].text")
                guard text.count <= 4096, !text.contains("\0"), !text.unicodeScalars.contains(where: {
                    $0.value < 0x20 && $0 != "\n" && $0 != "\t"
                }) else {
                    throw JobFailure(
                        code: "INVALID_JOB",
                        message: "spec.actions[\(index)].text must be at most 4096 characters without control characters.",
                        retryable: false
                    )
                }
                actions.append(WebAction(
                    kind: kind, selector: selector, milliseconds: nil, timeoutMilliseconds: nil,
                    text: text, x: nil, y: nil, script: nil
                ))
            case .scroll:
                let x = try intValue(object["x"], default: 0, name: "actions[\(index)].x", range: 0...1_000_000)
                let y = try intValue(object["y"], default: 0, name: "actions[\(index)].y", range: 0...1_000_000)
                actions.append(WebAction(
                    kind: kind, selector: nil, milliseconds: nil, timeoutMilliseconds: nil,
                    text: nil, x: x, y: y, script: nil
                ))
            case .eval:
                let script = try requiredString(object["script"], name: "actions[\(index)].script")
                guard !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      script.count <= 8192 else {
                    throw JobFailure(
                        code: "INVALID_JOB",
                        message: "spec.actions[\(index)].script must be a non-empty string of at most 8192 characters.",
                        retryable: false
                    )
                }
                actions.append(WebAction(
                    kind: kind, selector: nil, milliseconds: nil, timeoutMilliseconds: nil,
                    text: nil, x: nil, y: nil, script: script
                ))
            }
        }
        return actions
    }

    static func headersValue(_ value: JSONValue?) throws -> [String: String] {
        guard let value else { return [:] }
        guard let object = value.objectValue else {
            throw JobFailure(code: "INVALID_JOB", message: "spec.headers must be an object.", retryable: false)
        }
        guard object.count <= 50 else {
            throw JobFailure(
                code: "INVALID_JOB",
                message: "spec.headers can contain at most 50 headers.",
                retryable: false
            )
        }
        let forbidden: Set<String> = ["host", "content-length", "connection", "cookie", "transfer-encoding"]
        var headers: [String: String] = [:]
        for (key, item) in object {
            let name = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard name.range(of: #"^[A-Za-z0-9-]{1,64}$"#, options: .regularExpression) != nil else {
                throw JobFailure(
                    code: "INVALID_JOB",
                    message: "spec.headers has an invalid header name: \(name).",
                    retryable: false
                )
            }
            guard !forbidden.contains(name.lowercased()) else {
                throw JobFailure(
                    code: "INVALID_JOB",
                    message: "spec.headers cannot set \(name); use cookies or the URL.",
                    retryable: false
                )
            }
            guard let text = item.stringValue, text.count <= 1024,
                  !text.contains("\r"), !text.contains("\n"), !text.contains("\0") else {
                throw JobFailure(
                    code: "INVALID_JOB",
                    message: "spec.headers[\(name)] must be a single-line string of at most 1024 characters.",
                    retryable: false
                )
            }
            headers[name] = text
        }
        guard let encoded = try? JSONEncoder().encode(headers), encoded.count <= 16 * 1024 else {
            throw JobFailure(
                code: "INVALID_JOB",
                message: "spec.headers is larger than 16 KiB.",
                retryable: false
            )
        }
        return headers
    }

    static func cookiesValue(_ value: JSONValue?) throws -> [WebCookie] {
        guard let value else { return [] }
        guard let items = value.arrayValue else {
            throw JobFailure(code: "INVALID_JOB", message: "spec.cookies must be a list.", retryable: false)
        }
        guard items.count <= 50 else {
            throw JobFailure(
                code: "INVALID_JOB",
                message: "spec.cookies can contain at most 50 cookies.",
                retryable: false
            )
        }
        var cookies: [WebCookie] = []
        for (index, item) in items.enumerated() {
            guard let object = item.objectValue else {
                throw JobFailure(
                    code: "INVALID_JOB",
                    message: "spec.cookies[\(index)] must be an object.",
                    retryable: false
                )
            }
            let unknown = object.keys
                .filter { !["name", "value", "domain", "path", "secure"].contains($0) }
                .sorted()
            guard unknown.isEmpty else {
                throw JobFailure(
                    code: "INVALID_JOB",
                    message: "unknown spec.cookies[\(index)] key(s): \(unknown.joined(separator: ", ")).",
                    retryable: false
                )
            }
            guard let name = object["name"]?.stringValue,
                  name.range(of: #"^[A-Za-z0-9_.-]{1,64}$"#, options: .regularExpression) != nil else {
                throw JobFailure(
                    code: "INVALID_JOB",
                    message: "spec.cookies[\(index)].name is not a valid cookie name.",
                    retryable: false
                )
            }
            guard let text = object["value"]?.stringValue, text.count <= 4096,
                  !text.contains("\r"), !text.contains("\n"), !text.contains("\0") else {
                throw JobFailure(
                    code: "INVALID_JOB",
                    message: "spec.cookies[\(index)].value must be a single-line string of at most 4096 characters.",
                    retryable: false
                )
            }
            var domain: String?
            if let rawDomain = object["domain"], rawDomain != .null {
                guard let candidate = rawDomain.stringValue else {
                    throw JobFailure(
                        code: "INVALID_JOB",
                        message: "spec.cookies[\(index)].domain is not a valid host.",
                        retryable: false
                    )
                }
                let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                let cleaned = trimmed.hasPrefix(".") ? String(trimmed.dropFirst()) : trimmed
                guard !trimmed.isEmpty, trimmed.count <= 255,
                      cleaned.range(of: #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*$"#,
                                    options: .regularExpression) != nil else {
                    throw JobFailure(
                        code: "INVALID_JOB",
                        message: "spec.cookies[\(index)].domain is not a valid host.",
                        retryable: false
                    )
                }
                domain = cleaned
            }
            let path: String
            if let rawPath = object["path"] {
                guard let candidate = rawPath.stringValue else {
                    throw JobFailure(
                        code: "INVALID_JOB",
                        message: "spec.cookies[\(index)].path must start with / and be at most 255 characters.",
                        retryable: false
                    )
                }
                path = candidate
            } else {
                path = "/"
            }
            guard path.hasPrefix("/"), path.count <= 255,
                  !path.unicodeScalars.contains(where: { $0.value < 0x20 }) else {
                throw JobFailure(
                    code: "INVALID_JOB",
                    message: "spec.cookies[\(index)].path must start with / and be at most 255 characters.",
                    retryable: false
                )
            }
            let secure = try boolValue(
                object["secure"], default: false, name: "cookies[\(index)].secure"
            )
            cookies.append(WebCookie(
                name: name, value: text, domain: domain, path: path, secure: secure
            ))
        }
        return cookies
    }

    static func checkKeys(_ spec: [String: JSONValue], allowed: Set<String>, jobType: String) throws {
        let unknown = spec.keys.filter { !allowed.contains($0) }.sorted()
        guard unknown.isEmpty else {
            throw JobFailure(
                code: "INVALID_JOB",
                message: "Unknown \(jobType) spec key(s): \(unknown.joined(separator: ", ")).",
                retryable: false
            )
        }
    }
}

enum WebShotFormat: String, Equatable {
    case png
    case jpeg

    var fileExtension: String { self == .png ? "png" : "jpg" }
    var outputKind: String { rawValue }
    var mediaType: String { self == .png ? "image/png" : "image/jpeg" }
}

enum WebActionKind: String, Equatable {
    case wait
    case waitForSelector = "wait_for_selector"
    case click
    case type
    case scroll
    case eval
}

struct WebAction: Equatable {
    let kind: WebActionKind
    let selector: String?
    let milliseconds: Int?
    let timeoutMilliseconds: Int?
    let text: String?
    let x: Int?
    let y: Int?
    let script: String?
}

struct WebCookie: Equatable {
    let name: String
    let value: String
    let domain: String?
    let path: String
    let secure: Bool
}

/// A screenshot request decoded from `spec_json` for a `web_shot` job.
struct WebShotSpec: Equatable {
    static let allowedKeys: Set<String> = [
        "url", "width", "height", "scale", "wait_ms", "full_page", "format", "quality",
        "actions", "headers", "cookies", "capture_console", "capture_network",
    ]
    static let maxFullPageHeight = 16_384
    static let maxScaledEdge = 8_192.0
    static let maxPixels = 64_000_000.0

    let url: URL
    let width: Int
    let height: Int
    let scale: Double
    let waitMilliseconds: Int
    let fullPage: Bool
    let format: WebShotFormat
    let quality: Int
    let actions: [WebAction]
    let headers: [String: String]
    let cookies: [WebCookie]
    let captureConsole: Bool
    let captureNetwork: Bool

    init(spec: [String: JSONValue]) throws {
        try SiteSpecValidation.checkKeys(spec, allowed: Self.allowedKeys, jobType: "web_shot")
        guard let urlText = spec["url"]?.stringValue else {
            throw JobFailure(
                code: "INVALID_JOB",
                message: "A web_shot job needs a url in its spec.",
                retryable: false
            )
        }
        let url = try SiteSpecValidation.cleanURL(urlText)
        let width = try SiteSpecValidation.intValue(spec["width"], default: 1280, name: "width", range: 64...4096)
        let height = try SiteSpecValidation.intValue(spec["height"], default: 800, name: "height", range: 64...4096)
        let scale = try SiteSpecValidation.scaleValue(spec["scale"])
        let waitMilliseconds = try SiteSpecValidation.intValue(
            spec["wait_ms"], default: 1500, name: "wait_ms", range: 0...30_000
        )
        let fullPage = try SiteSpecValidation.boolValue(spec["full_page"], default: false, name: "full_page")
        let formatText = try SiteSpecValidation.stringValue(spec["format"], default: "png", name: "format")
        guard let format = WebShotFormat(rawValue: formatText) else {
            throw JobFailure(
                code: "INVALID_JOB",
                message: "spec.format must be 'png' or 'jpeg'.",
                retryable: false
            )
        }
        let quality: Int
        if format == .jpeg {
            quality = try SiteSpecValidation.intValue(
                spec["quality"], default: 85, name: "quality", range: 1...100
            )
        } else {
            if spec["quality"] != nil {
                throw JobFailure(
                    code: "INVALID_JOB",
                    message: "spec.quality applies only to jpeg screenshots.",
                    retryable: false
                )
            }
            quality = 85
        }
        let scaledWidth = Double(width) * scale
        let scaledHeight = Double(height) * scale
        if scaledWidth > Self.maxScaledEdge || scaledHeight > Self.maxScaledEdge {
            throw JobFailure(
                code: "INVALID_JOB",
                message: "Scaled screenshot edges must be 8192 pixels or less.",
                retryable: false
            )
        }
        if scaledWidth * scaledHeight > Self.maxPixels {
            throw JobFailure(
                code: "INVALID_JOB",
                message: "Screenshot output must be 64 megapixels or less.",
                retryable: false
            )
        }
        let actions = try SiteSpecValidation.actionsValue(spec["actions"])
        let headers = try SiteSpecValidation.headersValue(spec["headers"])
        let cookies = try SiteSpecValidation.cookiesValue(spec["cookies"])
        let captureConsole = try SiteSpecValidation.boolValue(
            spec["capture_console"], default: false, name: "capture_console"
        )
        let captureNetwork = try SiteSpecValidation.boolValue(
            spec["capture_network"], default: false, name: "capture_network"
        )
        self.url = url
        self.width = width
        self.height = height
        self.scale = scale
        self.waitMilliseconds = waitMilliseconds
        self.fullPage = fullPage
        self.format = format
        self.quality = quality
        self.actions = actions
        self.headers = headers
        self.cookies = cookies
        self.captureConsole = captureConsole
        self.captureNetwork = captureNetwork
    }

    var scaledWidth: Int { max(1, Int((Double(width) * scale).rounded())) }
    var scaledHeight: Int { max(1, Int((Double(height) * scale).rounded())) }
    var outputKind: String { format.outputKind }
}

/// A LAN site-server request decoded from `spec_json` for a `serve` job.
struct ServeSpec: Equatable {
    static let allowedKeys: Set<String> = ["serve_seconds", "port", "index", "token"]

    let serveSeconds: Double
    let port: UInt16?
    let index: String
    let token: String?

    init(spec: [String: JSONValue]) throws {
        try SiteSpecValidation.checkKeys(spec, allowed: Self.allowedKeys, jobType: "serve")
        if let value = spec["serve_seconds"] {
            guard let number = value.numberValue, number.isFinite else {
                throw JobFailure(
                    code: "INVALID_JOB",
                    message: "spec.serve_seconds must be a number.",
                    retryable: false
                )
            }
            guard number >= 10, number <= 3600 else {
                throw JobFailure(
                    code: "INVALID_JOB",
                    message: "spec.serve_seconds must be between 10 and 3600.",
                    retryable: false
                )
            }
            self.serveSeconds = number
        } else {
            self.serveSeconds = 600
        }
        let port = try SiteSpecValidation.intValue(spec["port"], default: 0, name: "port", range: 0...65_535)
        if port > 0, port < 1024 {
            throw JobFailure(
                code: "INVALID_JOB",
                message: "spec.port must be 0 or between 1024 and 65535.",
                retryable: false
            )
        }
        self.port = port == 0 ? nil : UInt16(port)
        let rawIndex = try SiteSpecValidation.stringValue(spec["index"], default: "index.html", name: "index")
        self.index = try SiteSpecValidation.relativePath(rawIndex, name: "index")
        self.token = try SiteSpecValidation.tokenValue(spec["token"], name: "token")
    }
}

/// A live-view request decoded from `spec_json` for a `view` job.
struct ViewSpec: Equatable {
    static let allowedKeys: Set<String> = ["url"]

    let url: URL

    init(spec: [String: JSONValue]) throws {
        try SiteSpecValidation.checkKeys(spec, allowed: Self.allowedKeys, jobType: "view")
        guard let urlText = spec["url"]?.stringValue else {
            throw JobFailure(
                code: "INVALID_JOB",
                message: "A view job needs a url in its spec.",
                retryable: false
            )
        }
        self.url = try SiteSpecValidation.cleanURL(urlText)
    }
}
