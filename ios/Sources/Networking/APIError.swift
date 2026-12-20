import Foundation

enum APIError: Error, LocalizedError, Equatable {
    case invalidURL(String)
    case http(status: Int, code: String, message: String)
    case transport(String)
    case invalidResponse(String)
    case decoding(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let value):
            return "Invalid server address: \(value)"
        case .http(_, let code, let message):
            return "\(code): \(message)"
        case .transport(let message):
            return message
        case .invalidResponse(let message):
            return "Unexpected response: \(message)"
        case .decoding(let message):
            return "Could not read server response: \(message)"
        }
    }

    var statusCode: Int? {
        if case .http(let status, _, _) = self { return status }
        return nil
    }

    var code: String? {
        switch self {
        case .http(_, let code, _): return code
        default: return nil
        }
    }

    var message: String {
        switch self {
        case .http(_, _, let message): return message
        default: return errorDescription ?? "Error"
        }
    }

    /// True when the connection itself is gone rather than the server refusing us.
    var isConnectivityFailure: Bool {
        if case .transport = self { return true }
        if case .invalidResponse = self { return true }
        if case .http(let status, _, _) = self { return status >= 500 }
        return false
    }

    /// Lease no longer belongs to this worker (expired, reassigned, or job terminal).
    var isLeaseLost: Bool {
        switch self {
        case .http(let status, let code, _):
            return status == 410 || code == "LEASE_LOST" || code == "LEASE_EXPIRED" || code == "JOB_NOT_FOUND"
        default:
            return false
        }
    }
}

enum JSONCoding {
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .useDefaultKeys
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .useDefaultKeys
        return decoder
    }
}

enum UploadError: Error, LocalizedError {
    case invalidUploadStatus
    case convertedToURLStatus(UUID, HTTPURLResponse, Int, Int)

    var errorDescription: String? {
        switch self {
        case .invalidUploadStatus: return "The server sent an invalid upload status."
        case .convertedToURLStatus: return "Could not read the upload response."
        }
    }
}

extension APIError {
    static func fromStatus(_ response: HTTPURLResponse, body: Data) -> APIError {
        let status = response.statusCode
        if let parsed = try? JSONCoding.decoder().decode(ErrorEnvelope.self, from: body) {
            return .http(status: status, code: parsed.error.code, message: parsed.error.message)
        }
        let text = String(data: body.prefix(300), encoding: .utf8) ?? "HTTP \(status)"
        return .http(status: status, code: "HTTP_\(status)", message: text)
    }
}

struct ErrorEnvelope: Decodable {
    struct Payload: Decodable {
        let code: String
        let message: String
    }

    let error: Payload
}
