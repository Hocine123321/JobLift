import Foundation

/// A failure reported to the PC with a stable, machine-readable code.
struct JobFailure: Error, LocalizedError, Equatable {
    let code: String
    let message: String
    let retryable: Bool

    init(code: String, message: String, retryable: Bool = false) {
        self.code = code
        self.message = message
        self.retryable = retryable
    }

    var errorDescription: String? { message }
}

extension JobFailure {
    static func cancelled(_ message: String = "Cancelled") -> JobFailure {
        JobFailure(code: "CANCELED", message: message, retryable: false)
    }

    static func leaseLost(_ message: String = "The job lease no longer belongs to this phone.") -> JobFailure {
        JobFailure(code: "LEASE_LOST", message: message, retryable: false)
    }

    static func connectivity(_ message: String) -> JobFailure {
        JobFailure(code: "CONNECTION_LOST", message: message, retryable: true)
    }
}

/// High-level worker state shown in the dashboard.
enum WorkerRunState: String {
    case disconnected
    case idle
    case receiving
    case processing
    case uploading
    case paused
    case thermalThrottling

    var title: String {
        switch self {
        case .disconnected: return "Disconnected"
        case .idle: return "Idle"
        case .receiving: return "Receiving"
        case .processing: return "Processing"
        case .uploading: return "Uploading"
        case .paused: return "Paused"
        case .thermalThrottling: return "Thermal throttling"
        }
    }

    var detail: String {
        switch self {
        case .disconnected: return "No connection to the PC server"
        case .idle: return "Waiting for the next job"
        case .receiving: return "Downloading the input media"
        case .processing: return "Encoding with Apple media frameworks"
        case .uploading: return "Sending the verified output back"
        case .paused: return "Not accepting new jobs"
        case .thermalThrottling: return "Adaptive workload reduced for device temperature"
        }
    }

    var isWorking: Bool {
        self == .receiving || self == .processing || self == .uploading || self == .thermalThrottling
    }
}

enum ConnectionPhase: Equatable {
    case disconnected
    case connecting
    case connected
    case authFailed(String)

    var title: String {
        switch self {
        case .disconnected: return "Disconnected"
        case .connecting: return "Connecting"
        case .connected: return "Connected"
        case .authFailed: return "Authentication failed"
        }
    }
}

struct DiscoveredServer: Identifiable, Equatable {
    let id: String
    let name: String
    let url: URL
    let host: String
    let port: Int
    let version: String?
    let source: String

    var addressLabel: String {
        "\(host):\(port)"
    }
}

enum HardwareEncodingMode: String, CaseIterable, Codable, Identifiable {
    case prefer
    case require
    case off

    var id: String { rawValue }

    var label: String {
        switch self {
        case .prefer: return "Prefer hardware"
        case .require: return "Require hardware"
        case .off: return "No hardware gate"
        }
    }

    var detail: String {
        switch self {
        case .prefer:
            return "Accept H.264 or HEVC jobs whenever an encoder exists. iOS selects the hardware encoder when it can."
        case .require:
            return "Only claim a job when the runtime VideoToolbox encoder list reports hardware encoding for that codec."
        case .off:
            return "Ignore hardware capability when routing. The writer still uses whatever encoder iOS selects."
        }
    }
}

enum ResolutionLimit: String, CaseIterable, Codable, Identifiable {
    case p720
    case p1080
    case p1440
    case p2160
    case unlimited

    var id: String { rawValue }

    var label: String {
        switch self {
        case .p720: return "720p"
        case .p1080: return "1080p"
        case .p1440: return "1440p"
        case .p2160: return "4K (2160p)"
        case .unlimited: return "No limit"
        }
    }

    var edges: (long: Int, short: Int)? {
        switch self {
        case .p720: return (1280, 720)
        case .p1080: return (1920, 1080)
        case .p1440: return (2560, 1440)
        case .p2160: return (3840, 2160)
        case .unlimited: return nil
        }
    }
}

enum PreferredCodec: String, CaseIterable, Codable, Identifiable {
    case h264
    case hevc

    var id: String { rawValue }
    var label: String { self == .hevc ? "HEVC (H.265)" : "H.264" }
}

enum AppTab: String, CaseIterable, Identifiable {
    case dashboard
    case jobs
    case connection
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dashboard: return "Dashboard"
        case .jobs: return "Jobs"
        case .connection: return "Connection"
        case .settings: return "Settings"
        }
    }

    var symbol: String {
        switch self {
        case .dashboard: return "waveform.path.ecg"
        case .jobs: return "film.stack"
        case .connection: return "network"
        case .settings: return "gearshape"
        }
    }
}

enum Format {
    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        return formatter
    }()

    static func bytes(_ value: Int64?) -> String {
        guard let value, value > 0 else { return "0 B" }
        return byteFormatter.string(fromByteCount: value)
    }

    static func bytes(_ value: Int) -> String {
        bytes(Int64(value))
    }

    static func duration(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "—" }
        let total = Int(seconds.rounded())
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 { return String(format: "%dh %02dm", hours, minutes) }
        if minutes > 0 { return String(format: "%dm %02ds", minutes, secs) }
        return String(format: "%.1fs", seconds)
    }

    static func eta(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "—" }
        if seconds < 60 { return String(format: "%.0fs", seconds) }
        if seconds < 3600 { return String(format: "%dm %02ds", Int(seconds) / 60, Int(seconds) % 60) }
        return String(format: "%dh %02dm", Int(seconds) / 3600, (Int(seconds) % 3600) / 60)
    }

    /// HH:MM:SS for render timecode; video editors read this faster than percent.
    static func timecode(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "--:--:--" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return String(format: "%02d:%02d:%02d", hours, minutes, secs)
    }

    static func speed(_ value: Double?) -> String {
        guard let value, value.isFinite, value > 0 else { return "—" }
        return String(format: "%.2fx", value)
    }

    static func percent(_ value: Double) -> String {
        String(format: "%.0f%%", min(100, max(0, value * 100)))
    }

    static func temperatureState(_ value: String?) -> String {
        guard let value else { return "Unknown" }
        switch value.lowercased() {
        case "nominal": return "Nominal"
        case "fair": return "Fair"
        case "serious": return "Serious"
        case "critical": return "Critical"
        default: return value.capitalized
        }
    }

    static func parseDate(_ value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: value) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: value)
    }

    static func relative(_ value: String?) -> String {
        guard let date = parseDate(value) else { return "—" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    static func clock(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .medium
        return formatter.string(from: date)
    }

    static func dayAndTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}

/// Parse a user-entered PC address into a base URL.
/// Accepts `192.168.1.20`, `192.168.1.20:8765`, `http://pc.local:8765`, and full URLs.
func normalizeServerAddress(_ input: String) -> URL? {
    var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, !text.contains(" ") else { return nil }
    if !text.contains("://") {
        text = "http://" + text
    }
    guard var components = URLComponents(string: text) else { return nil }
    guard let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
    components.scheme = scheme
    guard let host = components.host, !host.isEmpty else { return nil }
    if components.port == nil { components.port = 8765 }
    components.path = ""
    components.query = nil
    components.fragment = nil
    guard let url = components.url else { return nil }
    return url
}

func serverAddressLabel(_ url: URL?) -> String {
    guard let url else { return "Not connected" }
    let host = url.host ?? "unknown"
    if let port = url.port { return "\(host):\(port)" }
    return host
}
