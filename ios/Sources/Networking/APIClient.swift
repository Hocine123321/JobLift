import Foundation

/// Small async HTTP client for the RenderNode server protocol.
/// All large media transfers live in `FileTransferService`; this type handles
/// JSON control calls and raw chunk uploads.
final class APIClient: @unchecked Sendable {
    let baseURL: URL
    let token: String?
    private let session: URLSession

    init(baseURL: URL, token: String?) {
        self.baseURL = baseURL
        self.token = token
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 65
        configuration.timeoutIntervalForResource = 3600
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.waitsForConnectivity = false
        self.session = URLSession(configuration: configuration)
    }

    // MARK: - Public API

    func health() async throws -> HealthResponse {
        try await send("GET", "api/health", authorized: false)
    }

    func serverInfo() async throws -> ServerInfo {
        try await send("GET", "api/server/info", authorized: false)
    }

    func pair(
        code: String,
        workerName: String,
        model: String,
        osVersion: String,
        appVersion: String,
        protocolVersion: Int = 1
    ) async throws -> PairResponse {
        struct Body: Encodable {
            let code: String
            let workerName: String
            let model: String
            let osVersion: String
            let appVersion: String
            let protocolVersion: Int

            enum CodingKeys: String, CodingKey {
                case code, model
                case workerName = "worker_name"
                case osVersion = "os_version"
                case appVersion = "app_version"
                case protocolVersion = "protocol_version"
            }
        }
        return try await send(
            "POST",
            "api/pair/complete",
            body: Body(
                code: code,
                workerName: workerName,
                model: model,
                osVersion: osVersion,
                appVersion: appVersion,
                protocolVersion: protocolVersion
            ),
            authorized: false
        )
    }

    func register(_ request: RegisterRequest) async throws -> RegisterResponse {
        try await send("POST", "api/workers/register", body: request)
    }

    func workerMe() async throws -> RegisterResponse {
        try await send("GET", "api/workers/me")
    }

    func heartbeat(_ request: HeartbeatRequest) async throws -> HeartbeatResponse {
        try await send("POST", "api/workers/heartbeat", body: request)
    }

    func nextJob(waitSeconds: Double = 0) async throws -> LeaseJob? {
        struct Body: Encodable {
            let waitSeconds: Double
            enum CodingKeys: String, CodingKey { case waitSeconds = "wait_seconds" }
        }
        return try await sendOptional("POST", "api/jobs/next", body: Body(waitSeconds: waitSeconds))
    }

    func ack(jobId: String, leaseToken: String) async throws -> LeaseAckResponse {
        try await send("POST", "api/jobs/\(jobId)/ack", leaseToken: leaseToken)
    }

    func progress(jobId: String, leaseToken: String, body: ProgressRequest) async throws -> ProgressResponse {
        try await send("POST", "api/jobs/\(jobId)/progress", body: body, leaseToken: leaseToken)
    }

    @discardableResult
    func fail(jobId: String, leaseToken: String, body: FailRequest) async throws -> JobSummary? {
        try await sendOptional("POST", "api/jobs/\(jobId)/fail", body: body, leaseToken: leaseToken)
    }

    @discardableResult
    func release(jobId: String, leaseToken: String, reason: String) async throws -> JobSummary {
        try await send(
            "POST",
            "api/jobs/\(jobId)/release",
            body: ReleaseRequest(reason: reason),
            leaseToken: leaseToken
        )
    }

    func initOutputUpload(
        jobId: String,
        leaseToken: String,
        filename: String,
        sizeBytes: Int64,
        sha256: String,
        restart: Bool
    ) async throws -> UploadResponse {
        let body = OutputUploadInitRequest(filename: filename, sizeBytes: sizeBytes, sha256: sha256, restart: restart)
        return try await send("POST", "api/jobs/\(jobId)/output", body: body, leaseToken: leaseToken)
    }

    func outputUploadStatus(jobId: String, uploadId: String) async throws -> UploadResponse {
        try await send("GET", "api/jobs/\(jobId)/output/\(uploadId)")
    }

    func putOutputChunk(
        jobId: String,
        uploadId: String,
        index: Int,
        leaseToken: String,
        data: Data
    ) async throws -> UploadResponse {
        try await send(
            "PUT",
            "api/jobs/\(jobId)/output/\(uploadId)/chunks/\(index)",
            rawBody: data,
            contentType: "application/octet-stream",
            leaseToken: leaseToken
        )
    }

    func finalizeOutputUpload(jobId: String, uploadId: String, leaseToken: String) async throws -> UploadResponse {
        try await send("POST", "api/jobs/\(jobId)/output/\(uploadId)/finalize", leaseToken: leaseToken)
    }

    func complete(jobId: String, leaseToken: String, outputUploadId: String) async throws -> JobSummary {
        try await send(
            "POST",
            "api/jobs/\(jobId)/complete",
            body: CompleteRequest(outputUploadId: outputUploadId),
            leaseToken: leaseToken
        )
    }

    func listJobs(limit: Int = 100) async throws -> [JobSummary] {
        let response: JobListResponse = try await send(
            "GET",
            "api/jobs",
            query: [URLQueryItem(name: "limit", value: String(limit))]
        )
        return response.jobs
    }

    func cancelJob(jobId: String) async throws -> JobSummary {
        try await send("POST", "api/jobs/\(jobId)/cancel")
    }

    func retryJob(jobId: String) async throws -> JobSummary {
        try await send("POST", "api/jobs/\(jobId)/retry")
    }

    /// Resolve a server-relative media path (lease payload `input.url`) or pass
    /// through an absolute URL.
    func absoluteURL(for path: String) -> URL? {
        if let url = URL(string: path), url.scheme != nil {
            return url
        }
        let trimmed = path.hasPrefix("/") ? String(path.dropFirst()) : path
        return baseURL.appendingPathComponent(trimmed)
    }

    // MARK: - Transport

    private func makeURL(_ path: String, query: [URLQueryItem]) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw APIError.invalidURL(baseURL.absoluteString)
        }
        let basePath = components.path
        let trimmedBase = basePath.hasSuffix("/") ? String(basePath.dropLast()) : basePath
        let trimmedPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        components.path = trimmedBase + "/" + trimmedPath
        if !query.isEmpty {
            components.queryItems = query
        }
        guard let url = components.url else { throw APIError.invalidURL(baseURL.absoluteString) }
        return url
    }

    private func execute(
        _ method: String,
        _ path: String,
        query: [URLQueryItem] = [],
        bodyData: Data? = nil,
        contentType: String? = nil,
        leaseToken: String? = nil,
        authorized: Bool = true
    ) async throws -> (Data, HTTPURLResponse) {
        let url = try makeURL(path, query: query)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if authorized, let token, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let leaseToken {
            request.setValue(leaseToken, forHTTPHeaderField: "X-Lease-Token")
        }
        if let bodyData {
            request.httpBody = bodyData
            request.setValue(contentType ?? "application/json", forHTTPHeaderField: "Content-Type")
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw APIError.transport(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw APIError.invalidResponse("The server returned a non-HTTP response.")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.fromStatus(http, body: data)
        }
        return (data, http)
    }

    private func send<T: Decodable>(
        _ method: String,
        _ path: String,
        query: [URLQueryItem] = [],
        authorized: Bool = true
    ) async throws -> T {
        let (data, _) = try await execute(method, path, query: query, authorized: authorized)
        return try decode(T.self, from: data)
    }

    private func send<T: Decodable>(
        _ method: String,
        _ path: String,
        leaseToken: String?,
        authorized: Bool = true
    ) async throws -> T {
        let (data, _) = try await execute(
            method,
            path,
            leaseToken: leaseToken,
            authorized: authorized
        )
        return try decode(T.self, from: data)
    }

    private func send<T: Decodable, B: Encodable>(
        _ method: String,
        _ path: String,
        query: [URLQueryItem] = [],
        body: B,
        leaseToken: String? = nil,
        authorized: Bool = true
    ) async throws -> T {
        let data = try JSONCoding.encoder().encode(body)
        let (responseData, _) = try await execute(
            method,
            path,
            query: query,
            bodyData: data,
            leaseToken: leaseToken,
            authorized: authorized
        )
        return try decode(T.self, from: responseData)
    }

    private func sendOptional<T: Decodable>(
        _ method: String,
        _ path: String,
        query: [URLQueryItem] = [],
        authorized: Bool = true
    ) async throws -> T? {
        let (data, response) = try await execute(method, path, query: query, authorized: authorized)
        if response.statusCode == 204 || data.isEmpty { return nil }
        return try decode(T.self, from: data)
    }

    private func sendOptional<T: Decodable, B: Encodable>(
        _ method: String,
        _ path: String,
        query: [URLQueryItem] = [],
        body: B,
        leaseToken: String? = nil,
        authorized: Bool = true
    ) async throws -> T? {
        let data = try JSONCoding.encoder().encode(body)
        let (responseData, response) = try await execute(
            method,
            path,
            query: query,
            bodyData: data,
            leaseToken: leaseToken,
            authorized: authorized
        )
        if response.statusCode == 204 || responseData.isEmpty { return nil }
        return try decode(T.self, from: responseData)
    }

    private func send<T: Decodable>(
        _ method: String,
        _ path: String,
        rawBody: Data,
        contentType: String,
        leaseToken: String? = nil
    ) async throws -> T {
        let (responseData, _) = try await execute(
            method,
            path,
            bodyData: rawBody,
            contentType: contentType,
            leaseToken: leaseToken
        )
        return try decode(T.self, from: responseData)
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONCoding.decoder().decode(type, from: data)
        } catch {
            throw APIError.decoding(error.localizedDescription)
        }
    }
}
