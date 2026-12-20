import ActivityKit
import Foundation

/// The job a Live Activity is tracking. Attributes are fixed for the life of
/// the activity; everything that moves lives in `ContentState`.
struct JobActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// The real stage this iPhone is in. Nothing here is simulated.
        enum Phase: String, Codable, Hashable {
            case receiving
            case encoding
            case verifying
            case uploading
            case completed
            case failed
            case interrupted
            case canceled
        }

        var phase: Phase
        var overall: Double
        var encodedSeconds: Double?
        var totalSeconds: Double?
        var speed: Double?
        var etaSeconds: Double?
        var note: String?
        var updatedAt: Date

        var isActive: Bool {
            switch phase {
            case .receiving, .encoding, .verifying, .uploading:
                return true
            case .completed, .failed, .interrupted, .canceled:
                return false
            }
        }
    }

    let jobId: String
    let fileName: String
    let codec: String
    let resolution: String
}

extension JobActivityAttributes.ContentState.Phase {
    /// Maps the runner's stage name to the phase the activity displays.
    init(stage: String) {
        switch stage {
        case "downloading":
            self = .receiving
        case "validating", "encoding":
            self = .encoding
        case "verifying":
            self = .verifying
        case "uploading":
            self = .uploading
        case "completed":
            self = .completed
        case "failed":
            self = .failed
        case "canceled":
            self = .canceled
        case "interrupted":
            self = .interrupted
        default:
            self = .encoding
        }
    }

    /// Maps the outcome recorded in history to the phase the activity ends on.
    init(recordState: String) {
        switch recordState {
        case "completed":
            self = .completed
        case "failed":
            self = .failed
        case "canceled":
            self = .canceled
        default:
            self = .interrupted
        }
    }

    var label: String {
        switch self {
        case .receiving: return "Receiving"
        case .encoding: return "Encoding"
        case .verifying: return "Verifying"
        case .uploading: return "Uploading"
        case .completed: return "Completed"
        case .failed: return "Failed"
        case .interrupted: return "Interrupted"
        case .canceled: return "Canceled"
        }
    }

    /// Position on the four-stage rail: 0 receive, 1 encode, 2 verify, 3 upload.
    var stageIndex: Int {
        switch self {
        case .receiving: return 0
        case .encoding: return 1
        case .verifying: return 2
        case .uploading, .completed: return 3
        case .failed, .interrupted, .canceled: return 0
        }
    }
}

/// Formatting shared by the app and the widget extension so the Lock Screen
/// reads exactly like the dashboard.
enum JobActivityFormat {
    static func timecode(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "--:--:--" }
        let total = Int(seconds.rounded(.down))
        return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }

    static func percent(_ value: Double) -> String {
        String(format: "%.0f%%", min(100, max(0, value * 100)))
    }

    static func speed(_ value: Double?) -> String {
        guard let value, value.isFinite, value > 0 else { return "—" }
        return String(format: "%.2fx", value)
    }

    static func eta(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "—" }
        if seconds < 60 { return String(format: "%.0fs", seconds) }
        if seconds < 3600 { return String(format: "%dm %02ds", Int(seconds) / 60, Int(seconds) % 60) }
        return String(format: "%dh %02dm", Int(seconds) / 3600, (Int(seconds) % 3600) / 60)
    }

    static func bytes(_ value: Int64?) -> String {
        guard let value, value > 0 else { return "0 B" }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        return formatter.string(fromByteCount: value)
    }
}
