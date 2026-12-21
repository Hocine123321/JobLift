import Foundation

/// Connection and API shapes exchanged with the RenderNode PC server.
/// Optional fields are optional on purpose: the server is authoritative and
/// may omit values (for example `speed` before the first progress sample).

struct ServerInfo: Codable, Equatable {
    let name: String
    let id: String
    let version: String
    let protocolVersion: Int
    let leaseSeconds: Double
    let heartbeatIntervalSeconds: Double
    let chunkSize: Int
    let maxOutputBytes: Int64
    let outputRetentionSeconds: Double?

    enum CodingKeys: String, CodingKey {
        case name, id, version
        case protocolVersion = "protocol_version"
        case leaseSeconds = "lease_seconds"
        case heartbeatIntervalSeconds = "heartbeat_interval_seconds"
        case chunkSize = "chunk_size"
        case maxOutputBytes = "max_output_bytes"
        case outputRetentionSeconds = "output_retention_seconds"
    }
}

struct HealthResponse: Codable {
    let status: String
    let version: String
    let protocolVersion: Int
    let serverName: String
    let serverId: String
    let time: String?

    enum CodingKeys: String, CodingKey {
        case status, version, time
        case protocolVersion = "protocol_version"
        case serverName = "server_name"
        case serverId = "server_id"
    }
}

struct PairResponse: Codable {
    let workerId: String
    let token: String
    let server: ServerInfo

    enum CodingKeys: String, CodingKey {
        case workerId = "worker_id"
        case token, server
    }
}

enum CodecName: String, Codable, CaseIterable {
    case h264
    case hevc
    case copy

    var label: String {
        switch self {
        case .h264: return "H.264"
        case .hevc: return "HEVC"
        case .copy: return "Remux"
        }
    }
}

enum AudioMode: String, Codable {
    case aac
    case copy
    case none
}

struct AudioSpec: Codable, Equatable {
    var mode: AudioMode
    var bitrateKbps: Int?
    var channels: Int?

    enum CodingKeys: String, CodingKey {
        case mode
        case bitrateKbps = "bitrate_kbps"
        case channels
    }
}

/// A job exactly as the server leases it to this iPhone.
struct LeaseJob: Codable, Equatable {
    struct Input: Codable, Equatable {
        let name: String
        let sizeBytes: Int64
        let sha256: String?
        let url: String

        enum CodingKeys: String, CodingKey {
            case name
            case sizeBytes = "size_bytes"
            case sha256
            case url
        }
    }

    struct Output: Codable, Equatable {
        let name: String
        let container: String?
    }

    let id: String
    let state: String
    let jobType: String
    let codec: String
    let resolution: String
    let fps: JSONValue
    let quality: String?
    let videoBitrateKbps: Int?
    let audio: AudioSpec
    let priority: Int
    let metadata: [String: JSONValue]
    let spec: [String: JSONValue]?
    let outputKind: String?
    let requireHardware: Bool
    let allowUpscale: Bool
    let input: Input
    let output: Output
    let leaseToken: String
    let leaseExpiresAt: String?
    let cancelRequested: Bool

    enum CodingKeys: String, CodingKey {
        case id, state, codec, resolution, fps, quality, audio, priority, metadata, input, output, spec
        case jobType = "job_type"
        case outputKind = "output_kind"
        case videoBitrateKbps = "video_bitrate_kbps"
        case requireHardware = "require_hardware"
        case allowUpscale = "allow_upscale"
        case leaseToken = "lease_token"
        case leaseExpiresAt = "lease_expires_at"
        case cancelRequested = "cancel_requested"
    }

    /// Target frame rate: `nil` means keep the source rate.
    var targetFPS: Double? {
        switch fps {
        case .number(let value): return value > 0 ? value : nil
        default: return nil
        }
    }

    var metadataSummary: String? {
        guard !metadata.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(metadata), let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return text
    }
}

struct LeaseAckResponse: Codable {
    let job: LeaseJob
    let cancelRequested: Bool
    let leaseExpiresAt: String?

    enum CodingKeys: String, CodingKey {
        case job
        case cancelRequested = "cancel_requested"
        case leaseExpiresAt = "lease_expires_at"
    }
}

struct ProgressRequest: Codable {
    var progress: Double
    var stage: String
    var stageProgress: Double
    var encodedSeconds: Double?
    var totalSeconds: Double?
    var speed: Double?
    var etaSeconds: Double?
    var uploadedBytes: Int64?
    var outputBytes: Int64?
    var servedUrl: String?
    var diagnostics: [String: JSONValue]? = nil

    enum CodingKeys: String, CodingKey {
        case progress, stage, speed, diagnostics
        case stageProgress = "stage_progress"
        case encodedSeconds = "encoded_seconds"
        case totalSeconds = "total_seconds"
        case etaSeconds = "eta_seconds"
        case uploadedBytes = "uploaded_bytes"
        case outputBytes = "output_bytes"
        case servedUrl = "served_url"
    }
}

struct ProgressResponse: Codable {
    let jobId: String
    let state: String
    let cancelRequested: Bool
    let leaseExpiresAt: String?
    let serveDeadline: String?
    let serveStopRequested: Bool?

    enum CodingKeys: String, CodingKey {
        case jobId = "job_id"
        case state
        case cancelRequested = "cancel_requested"
        case leaseExpiresAt = "lease_expires_at"
        case serveDeadline = "serve_deadline"
        case serveStopRequested = "serve_stop_requested"
    }
}

struct FailRequest: Codable {
    let code: String
    let message: String
    let retryable: Bool
}

struct ReleaseRequest: Codable {
    let reason: String
}

struct CompleteRequest: Codable {
    let outputUploadId: String

    enum CodingKeys: String, CodingKey {
        case outputUploadId = "output_upload_id"
    }
}

struct JobViewResponse: Codable {
    let id: String
    let state: String
}

struct LeaseStatusResponse: Codable {
    let leaseValid: Bool?
    let jobFinished: Bool?
    let cancelRequested: Bool
    let leaseExpiresAt: String?
    let state: String?

    enum CodingKeys: String, CodingKey {
        case state
        case leaseValid = "lease_valid"
        case jobFinished = "job_finished"
        case cancelRequested = "cancel_requested"
        case leaseExpiresAt = "lease_expires_at"
    }
}

struct HeartbeatResponse: Codable {
    let serverTime: String?
    let lease: LeaseStatusResponse

    enum CodingKeys: String, CodingKey {
        case serverTime = "server_time"
        case lease
    }
}

struct UploadStatus: Codable, Equatable {
    struct ChunkRange: Codable, Equatable {
        let start: Int
        let end: Int
    }

    let uploadId: String
    let kind: String?
    let state: String
    let filename: String?
    let expectedSize: Int64
    let chunkSize: Int
    let chunkCount: Int
    let receivedChunks: Int
    let receivedBytes: Int64
    let missingChunks: Int
    let missingRanges: [ChunkRange]
    let complete: Bool

    enum CodingKeys: String, CodingKey {
        case kind, filename, state, complete
        case uploadId = "upload_id"
        case expectedSize = "expected_size"
        case chunkSize = "chunk_size"
        case chunkCount = "chunk_count"
        case receivedChunks = "received_chunks"
        case receivedBytes = "received_bytes"
        case missingChunks = "missing_chunks"
        case missingRanges = "missing_ranges"
    }
}

struct UploadResponse: Codable {
    let upload: UploadStatus
    let resumed: Bool?
}

struct OutputUploadInitRequest: Codable {
    let filename: String
    let sizeBytes: Int64
    let sha256: String
    let restart: Bool

    enum CodingKeys: String, CodingKey {
        case filename, restart, sha256
        case sizeBytes = "size_bytes"
    }
}

/// A worker setting that is also reported to the server as a capability.
struct WorkerCapabilities: Codable {
    struct CodecCapability: Codable {
        var encode: Bool
        var hardwareEncode: Bool
        var decode: Bool
        var hardwareDecode: Bool

        enum CodingKeys: String, CodingKey {
            case encode, decode
            case hardwareEncode = "hardware_encode"
            case hardwareDecode = "hardware_decode"
        }
    }

    struct EncoderInfo: Codable, Equatable {
        var codec: String
        var hardware: Bool
        var id: String
        var name: String
    }

    var codecs: [String: CodecCapability]
    var encoders: [EncoderInfo]
    var supportsMux: Bool
    var supportsShot: Bool
    var supportsServe: Bool
    var supportsView: Bool
    var hardwareEncodingMode: String
    var hardwareOnly: Bool
    var maxLongEdge: Int?
    var maxShortEdge: Int?
    var preferredCodec: String?
    var thermalState: String?
    var lowPowerMode: Bool
    var deviceModel: String?
    var osVersion: String?
    var appVersion: String?

    enum CodingKeys: String, CodingKey {
        case codecs, encoders
        case supportsMux = "supports_mux"
        case supportsShot = "supports_shot"
        case supportsServe = "supports_serve"
        case supportsView = "supports_view"
        case hardwareEncodingMode = "hardware_encoding_mode"
        case hardwareOnly = "hardware_only"
        case maxLongEdge = "max_long_edge"
        case maxShortEdge = "max_short_edge"
        case preferredCodec = "preferred_codec"
        case thermalState = "thermal_state"
        case lowPowerMode = "low_power_mode"
        case deviceModel = "device_model"
        case osVersion = "os_version"
        case appVersion = "app_version"
    }
}

struct RegisterRequest: Codable {
    let name: String
    let model: String
    let osVersion: String
    let appVersion: String
    let protocolVersion: Int
    let capabilities: WorkerCapabilities
    let thermalState: String?
    let batteryLevel: Double?
    let isCharging: Bool?
    let lowPowerMode: Bool
    let availability: String

    enum CodingKeys: String, CodingKey {
        case name, model, capabilities, availability
        case osVersion = "os_version"
        case appVersion = "app_version"
        case protocolVersion = "protocol_version"
        case thermalState = "thermal_state"
        case batteryLevel = "battery_level"
        case isCharging = "is_charging"
        case lowPowerMode = "low_power_mode"
    }
}

struct RegisterResponse: Codable {
    struct Worker: Codable {
        let id: String
        let name: String
        let online: Bool
        let availability: String
    }

    let worker: Worker
    let server: ServerInfo
}

struct HeartbeatRequest: Codable {
    let availability: String?
    let thermalState: String?
    let batteryLevel: Double?
    let isCharging: Bool?
    let lowPowerMode: Bool?
    let currentJobId: String?
    let leaseToken: String?
    let capabilities: WorkerCapabilities?
    let appState: String?

    enum CodingKeys: String, CodingKey {
        case availability, capabilities
        case thermalState = "thermal_state"
        case batteryLevel = "battery_level"
        case isCharging = "is_charging"
        case lowPowerMode = "low_power_mode"
        case currentJobId = "current_job_id"
        case leaseToken = "lease_token"
        case appState = "app_state"
    }
}

/// Loosely typed JSON so unknown server fields never break decoding.
enum JSONValue: Codable, Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "unsupported JSON value")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var numberValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }
}

/// A job as returned by `/api/jobs`, `/api/jobs/{id}` and job actions.
/// Everything is optional except identity so new server fields stay harmless.
struct JobSummary: Codable, Equatable, Identifiable {
    struct IO: Codable, Equatable {
        let name: String?
        let sizeBytes: Int64?
        let sha256: String?
        let uploadId: String?
        let available: Bool?
        let url: String?

        enum CodingKeys: String, CodingKey {
            case name, sha256, available, url
            case sizeBytes = "size_bytes"
            case uploadId = "upload_id"
        }
    }

    struct JobError: Codable, Equatable {
        let code: String
        let message: String
    }

    let id: String
    let state: String
    let jobType: String?
    let codec: String?
    let resolution: String?
    let fps: JSONValue?
    let quality: String?
    let videoBitrateKbps: Int?
    let audio: AudioSpec?
    let priority: Int?
    let metadata: [String: JSONValue]?
    let spec: [String: JSONValue]?
    let outputKind: String?
    let servedUrl: String?
    let requireHardware: Bool?
    let allowUpscale: Bool?
    let attempts: Int?
    let maxAttempts: Int?
    let workerId: String?
    let input: IO?
    let output: IO?
    let progress: Double?
    let stage: String?
    let stageProgress: Double?
    let encodedSeconds: Double?
    let totalSeconds: Double?
    let speed: Double?
    let etaSeconds: Double?
    let uploadedBytes: Int64?
    let outputBytes: Int64?
    let error: JobError?
    let cancelRequested: Bool?
    let retryOf: String?
    let createdAt: String?
    let queuedAt: String?
    let startedAt: String?
    let completedAt: String?
    let updatedAt: String?

    enum CodingKeys: String, CodingKey {
        case id, state, codec, resolution, fps, quality, audio, priority, metadata, input, output
        case progress, stage, speed, error, spec
        case jobType = "job_type"
        case outputKind = "output_kind"
        case servedUrl = "served_url"
        case videoBitrateKbps = "video_bitrate_kbps"
        case requireHardware = "require_hardware"
        case allowUpscale = "allow_upscale"
        case attempts
        case maxAttempts = "max_attempts"
        case workerId = "worker_id"
        case stageProgress = "stage_progress"
        case encodedSeconds = "encoded_seconds"
        case totalSeconds = "total_seconds"
        case etaSeconds = "eta_seconds"
        case uploadedBytes = "uploaded_bytes"
        case outputBytes = "output_bytes"
        case cancelRequested = "cancel_requested"
        case retryOf = "retry_of"
        case createdAt = "created_at"
        case queuedAt = "queued_at"
        case startedAt = "started_at"
        case completedAt = "completed_at"
        case updatedAt = "updated_at"
    }

    var displayName: String {
        output?.name ?? input?.name ?? id
    }

    var isTerminal: Bool {
        state == "completed" || state == "failed" || state == "canceled"
    }

    var isActive: Bool {
        state == "claimed" || state == "processing" || state == "uploading"
    }

    var stageLabel: String {
        switch stage ?? state {
        case "queued": return "Waiting"
        case "claimed": return "Claimed"
        case "downloading": return "Receiving"
        case "loading": return "Loading page"
        case "capturing": return "Capturing"
        case "validating": return "Validating"
        case "serving": return "Serving site"
        case "viewing": return "Viewing"
        case "encoding", "processing": return "Processing"
        case "verifying": return "Verifying output"
        case "uploading": return "Uploading"
        case "completed": return "Completed"
        case "failed": return "Failed"
        case "canceled": return "Canceled"
        default: return (stage ?? state).capitalized
        }
    }

    var stateLabel: String {
        switch state {
        case "queued": return "Waiting"
        case "claimed": return "Claimed"
        case "processing": return "Processing"
        case "uploading": return "Uploading"
        case "completed": return "Completed"
        case "failed": return "Failed"
        case "canceled": return "Canceled"
        default: return state.capitalized
        }
    }

    var stageFraction: Double {
        if state == "completed" { return 1 }
        return min(1, max(0, stageProgress ?? progress ?? 0))
    }

    var overallFraction: Double {
        if state == "completed" { return 1 }
        return min(1, max(0, progress ?? 0))
    }

    var sortDate: Date {
        Format.parseDate(updatedAt) ?? Format.parseDate(createdAt) ?? .distantPast
    }
}

struct JobListResponse: Codable {
    let jobs: [JobSummary]
}
