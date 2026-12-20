import Foundation

/// File transfers: resumable input download and chunked, restartable output
/// upload. Both stream through bounded buffers rather than loading a video into
/// memory.
enum FileTransferService {
    // MARK: - Input download

    /// Download the job input to `destination`, resuming a partial file with an
    /// HTTP Range request when possible. Retries transient network failures.
    static func downloadInput(
        api: APIClient,
        job: LeaseJob,
        leaseToken: String,
        to destination: URL,
        expectedSize: Int64,
        progress: @escaping (Int64, Int64) -> Void
    ) async throws -> URL {
        guard let token = api.token, !token.isEmpty else {
            throw JobFailure(code: "WORKER_TOKEN_MISSING", message: "The worker token is missing.", retryable: false)
        }
        guard let url = api.absoluteURL(for: job.input.url) else {
            throw JobFailure(code: "INVALID_JOB", message: "The input URL is invalid.", retryable: false)
        }
        guard expectedSize > 0 else {
            throw JobFailure(code: "INVALID_JOB", message: "The input size is invalid.", retryable: false)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let existing = try? fm.attributesOfItem(atPath: destination.path),
           let size = (existing[.size] as? NSNumber)?.int64Value, size > expectedSize {
            try? fm.removeItem(at: destination)
        }

        var lastError: Error?
        for attempt in 0..<4 {
            try Task.checkCancellation()
            let existing = fileSize(destination)
            if existing == expectedSize {
                progress(existing, expectedSize)
                return destination
            }
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue(leaseToken, forHTTPHeaderField: "X-Lease-Token")
            request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
            if existing > 0 {
                request.setValue("bytes=\(existing)-", forHTTPHeaderField: "Range")
            }
            let runner = DownloadTaskRunner()
            do {
                let (temporary, response) = try await runner.download(request) { written, _ in
                    progress(min(expectedSize, existing + written), expectedSize)
                }
                switch response.statusCode {
                case 206 where existing > 0:
                    try appendFile(temporary, to: destination)
                    try? fm.removeItem(at: temporary)
                case 200:
                    // Server sent the whole representation (fresh download or
                    // it chose not to satisfy the range). Replace the partial.
                    try? fm.removeItem(at: destination)
                    try fm.moveItem(at: temporary, to: destination)
                case 416:
                    try? fm.removeItem(at: temporary)
                    try? fm.removeItem(at: destination)
                    lastError = JobFailure(
                        code: "INPUT_RANGE_REJECTED",
                        message: "The server rejected the resume range; retrying from the beginning.",
                        retryable: true
                    )
                    continue
                default:
                    try? fm.removeItem(at: temporary)
                    throw APIError.http(
                        status: response.statusCode,
                        code: "HTTP_\(response.statusCode)",
                        message: "Unexpected HTTP \(response.statusCode) while downloading input."
                    )
                }
                let downloaded = fileSize(destination)
                progress(min(downloaded, expectedSize), expectedSize)
                if downloaded == expectedSize {
                    return destination
                }
                if downloaded > expectedSize {
                    try? fm.removeItem(at: destination)
                    throw JobFailure(
                        code: "INPUT_SIZE_MISMATCH",
                        message: "Downloaded input is larger than the size declared by the server.",
                        retryable: false
                    )
                }
                // A short 206/200 body: ask for the remaining bytes on the next
                // iteration(if the body ended early and connections are fine).
                lastError = JobFailure(
                    code: "INPUT_INCOMPLETE",
                    message: "Input download ended early.",
                    retryable: true
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as APIError where error.statusCode == 401 || error.statusCode == 403 || error.statusCode == 409 || error.isLeaseLost {
                throw error
            } catch {
                lastError = error
            }
            if attempt < 3 {
                try? await Task.sleep(nanoseconds: UInt64(250_000_000 * (attempt + 1)))
            }
        }
        if let lastError { throw lastError }
        throw JobFailure(code: "INPUT_DOWNLOAD_FAILED", message: "Input download failed.", retryable: true)
    }

    // MARK: - Output upload

    /// Upload a verified MP4 in server-sized chunks. A chunk may be retried on
    /// its own; chunks already received by the server are skipped using the
    /// `missing_ranges` returned by the output-init/status call. Returns the
    /// finalized upload id.
    static func uploadOutput(
        api: APIClient,
        jobId: String,
        leaseToken: String,
        filename: String,
        fileURL: URL,
        sizeBytes: Int64,
        sha256: String,
        progress: @escaping (Int64, Int64) -> Void,
        isCancelled: @escaping () -> Bool
    ) async throws -> String {
        try Task.checkCancellation()
        if isCancelled() { throw CancellationError() }

        var initial: UploadResponse
        do {
            initial = try await retrying {
                try await api.initOutputUpload(
                    jobId: jobId,
                    leaseToken: leaseToken,
                    filename: filename,
                    sizeBytes: sizeBytes,
                    sha256: sha256,
                    restart: false
                )
            }
        } catch let error as APIError where error.statusCode == 409 {
            // A stale/finalized upload from an earlier pass with different
            // parameters: explicitly replace it with this attempt's output.
            initial = try await retrying {
                try await api.initOutputUpload(
                    jobId: jobId,
                    leaseToken: leaseToken,
                    filename: filename,
                    sizeBytes: sizeBytes,
                    sha256: sha256,
                    restart: true
                )
            }
        }

        var upload = initial.upload
        if upload.complete {
            progress(upload.expectedSize, upload.expectedSize)
            return upload.uploadId
        }
        progress(upload.receivedBytes, upload.expectedSize)

        let chunkSize = upload.chunkSize
        let chunkCount = upload.chunkCount
        guard chunkSize > 0, chunkCount > 0 else {
            throw JobFailure(code: "UPLOAD_LAYOUT_INVALID", message: "The server returned an invalid chunk layout.", retryable: false)
        }
        let missing = missingIndices(ranges: upload.missingRanges, chunkCount: chunkCount, receivedChunks: upload.receivedChunks)
        guard !missing.isEmpty else {
            let finalized = try await retrying {
                try await api.finalizeOutputUpload(jobId: jobId, uploadId: upload.uploadId, leaseToken: leaseToken)
            }
            progress(finalized.upload.expectedSize, finalized.upload.expectedSize)
            return finalized.upload.uploadId
        }

        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        for index in missing {
            try Task.checkCancellation()
            if isCancelled() { throw CancellationError() }
            let offset = Int64(index) * Int64(chunkSize)
            let length = index == chunkCount - 1 ? Int(sizeBytes - offset) : chunkSize
            guard length > 0 else {
                throw JobFailure(code: "UPLOAD_LAYOUT_INVALID", message: "Invalid chunk length while uploading.", retryable: false)
            }
            try handle.seek(toOffset: UInt64(offset))
            guard let data = try handle.read(upToCount: length), data.count == length else {
                throw JobFailure(code: "OUTPUT_READ_FAILED", message: "Could not read output chunk \(index) from disk.", retryable: false)
            }
            let response = try await retrying {
                try await api.putOutputChunk(
                    jobId: jobId,
                    uploadId: upload.uploadId,
                    index: index,
                    leaseToken: leaseToken,
                    data: data
                )
            }
            upload = response.upload
            progress(upload.receivedBytes, upload.expectedSize)
        }

        try Task.checkCancellation()
        if isCancelled() { throw CancellationError() }
        let finalized = try await retrying {
            try await api.finalizeOutputUpload(jobId: jobId, uploadId: upload.uploadId, leaseToken: leaseToken)
        }
        guard finalized.upload.complete else {
            throw JobFailure(code: "OUTPUT_FINALIZE_FAILED", message: "The server did not verify the output upload.", retryable: true)
        }
        progress(finalized.upload.expectedSize, finalized.upload.expectedSize)
        return finalized.upload.uploadId
    }

    static func missingIndices(ranges: [UploadStatus.ChunkRange], chunkCount: Int, receivedChunks: Int) -> [Int] {
        if ranges.isEmpty {
            return receivedChunks >= chunkCount ? [] : Array(0..<chunkCount)
        }
        var indices: [Int] = []
        for range in ranges {
            guard range.start >= 0, range.end >= range.start, range.start < chunkCount else { continue }
            let upper = min(range.end, chunkCount - 1)
            guard range.start <= upper else { continue }
            for index in range.start...upper {
                indices.append(index)
            }
        }
        return Array(Set(indices)).sorted()
    }

    // MARK: - Retry helper

    private static func retrying<T>(
        attempts: Int = 4,
        _ operation: @escaping () async throws -> T
    ) async throws -> T {
        var lastError: Error?
        for attempt in 0..<attempts {
            try Task.checkCancellation()
            do {
                return try await operation()
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as APIError {
                lastError = error
                let transient = error.isConnectivityFailure || error.statusCode == 408 || error.statusCode == 429
                if !transient || attempt == attempts - 1 { throw error }
            } catch {
                lastError = error
                if attempt == attempts - 1 { throw error }
            }
            try? await Task.sleep(nanoseconds: UInt64(250_000_000 * (attempt + 1)))
        }
        if let lastError { throw lastError }
        throw JobFailure(code: "TRANSFER_RETRY_EXHAUSTED", message: "Transfer failed after retries.", retryable: true)
    }

    // MARK: - File helpers

    private static func fileSize(_ url: URL) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let number = attrs[.size] as? NSNumber else { return 0 }
        return number.int64Value
    }

    private static func appendFile(_ source: URL, to destination: URL) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: destination.path) {
            try fm.moveItem(at: source, to: destination)
            return
        }
        let destinationHandle = try FileHandle(forWritingTo: destination)
        let sourceHandle = try FileHandle(forReadingFrom: source)
        defer {
            try? destinationHandle.close()
            try? sourceHandle.close()
        }
        try destinationHandle.seekToEnd()
        while autoreleasepool(invoking: {
            guard let block = try? sourceHandle.read(upToCount: 1024 * 1024), let block, !block.isEmpty else {
                return false
            }
            do {
                try destinationHandle.write(contentsOf: block)
                return true
            } catch {
                return false
            }
        }) {}
        try destinationHandle.synchronize()
    }
}

/// One-shot URLSession download delegate that preserves the temporary file
/// before URLSession deletes it, and reports byte progress.
private final class DownloadTaskRunner: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(URL, HTTPURLResponse), Error>?
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var progress: ((Int64, Int64) -> Void)?
    private var temporaryURL: URL?
    private var httpResponse: HTTPURLResponse?
    private var finished = false
    private var cancelled = false
    private var taskError: Error?
    private var lastProgressAt: TimeInterval = 0

    func download(
        _ request: URLRequest,
        progress: @escaping (Int64, Int64) -> Void
    ) async throws -> (URL, HTTPURLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(URL, HTTPURLResponse), Error>) in
                let configuration = URLSessionConfiguration.ephemeral
                configuration.timeoutIntervalForRequest = 60
                configuration.timeoutIntervalForResource = 3600
                let queue = OperationQueue()
                queue.maxConcurrentOperationCount = 1
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
                lock.lock()
                self.session = session
                self.continuation = continuation
                self.progress = progress
                lock.unlock()
                let task = session.downloadTask(with: request)
                lock.lock()
                self.task = task
                let alreadyCancelled = cancelled
                lock.unlock()
                if alreadyCancelled {
                    task.cancel()
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    private func cancel() {
        lock.lock()
        if !cancelled {
            cancelled = true
            task?.cancel()
        }
        lock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let now = Date().timeIntervalSinceReferenceDate
        lock.lock()
        let shouldReport = now - lastProgressAt >= 0.2 || totalBytesWritten == totalBytesExpectedToWrite
        let callback = shouldReport ? progress : nil
        if shouldReport { lastProgressAt = now }
        lock.unlock()
        callback?(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("rendernode-download-\(UUID().uuidString).tmp")
        do {
            try FileManager.default.moveItem(at: location, to: temp)
            lock.lock()
            temporaryURL = temp
            lock.unlock()
        } catch {
            lock.lock()
            taskError = error
            lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        let temp = temporaryURL
        let response = task.response as? HTTPURLResponse
        let cancelled = self.cancelled
        let storedError = taskError
        self.session = nil
        lock.unlock()

        session.finishTasksAndInvalidate()

        if cancelled || (error as? URLError)?.code == .cancelled {
            if let temp { try? FileManager.default.removeItem(at: temp) }
            continuation?.resume(throwing: CancellationError())
            return
        }
        if let error {
            if let temp { try? FileManager.default.removeItem(at: temp) }
            continuation?.resume(throwing: APIError.transport(error.localizedDescription))
            return
        }
        if let storedError {
            if let temp { try? FileManager.default.removeItem(at: temp) }
            continuation?.resume(throwing: APIError.transport(storedError.localizedDescription))
            return
        }
        guard let temp, let response else {
            continuation?.resume(throwing: APIError.invalidResponse("The download finished without a response."))
            return
        }
        guard (200..<300).contains(response.statusCode) else {
            let body = (try? Data(contentsOf: temp)) ?? Data()
            try? FileManager.default.removeItem(at: temp)
            continuation?.resume(throwing: APIError.fromStatus(response, body: body))
            return
        }
        continuation?.resume(returning: (temp, response))
    }
}
