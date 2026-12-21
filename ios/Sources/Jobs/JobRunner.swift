import Foundation
import AVFoundation
import UIKit

struct JobProgressSnapshot: Equatable {
    let stage: String
    let stageProgress: Double
    let overall: Double
    let encodedSeconds: Double?
    let totalSeconds: Double?
    let speed: Double?
    let etaSeconds: Double?
    let uploadedBytes: Int64?
    let outputBytes: Int64?
    let servedUrl: String?
    var diagnostics: [String: JSONValue]? = nil

    func request() -> ProgressRequest {
        ProgressRequest(
            progress: overall,
            stage: stage,
            stageProgress: stageProgress,
            encodedSeconds: encodedSeconds,
            totalSeconds: totalSeconds,
            speed: speed,
            etaSeconds: etaSeconds,
            uploadedBytes: uploadedBytes,
            outputBytes: outputBytes,
            servedUrl: servedUrl,
            diagnostics: diagnostics
        )
    }
}

struct JobRunResult {
    let summary: JobSummary
    let verified: VerifiedOutput
    let outputSHA256: String
    let encodingSpeed: Double?
}

/// Executes one leased job end to end: validate spec, prepare the input,
/// acknowledge, run the real work (encode, screenshot, serve or view), verify,
/// upload and complete. Never reports success without a completed server
/// response and a verified local artifact.
@MainActor
final class JobRunner {
    let job: LeaseJob
    let leaseToken: String
    private let api: APIClient
    private let settings: AppSettings
    private let environment: EnvironmentMonitor
    private let capabilities: WorkerCapabilities

    // Progress/state hooks for the WorkerEngine UI.
    var onProgress: ((JobProgressSnapshot) -> Void)?
    var onRemoteCancel: (() -> Void)?
    var onLeaseLost: (() -> Void)?
    var onViewerSession: ((SiteViewerSession?) -> Void)?

    private let workRoot: URL
    private var workDirectory: URL?
    private var acked = false
    private var pendingSnapshot: JobProgressSnapshot?
    private var lastSentSnapshot: JobProgressSnapshot?
    private var senderTask: Task<Void, Never>?
    private var senderFinished = false
    private var remoteCancelNotified = false
    private var leaseLostNotified = false
    private var lastEncodingSpeed: Double?
    private var activeServedUrl: String?
    private var serveDeadline: Date?
    private var serveStopRequested = false

    init(
        job: LeaseJob,
        leaseToken: String,
        api: APIClient,
        settings: AppSettings,
        environment: EnvironmentMonitor,
        capabilities: WorkerCapabilities
    ) {
        self.job = job
        self.leaseToken = leaseToken
        self.api = api
        self.settings = settings
        self.environment = environment
        self.capabilities = capabilities
        self.workRoot = EnvironmentMonitor.workDirectory
    }

    // MARK: - Run

    func run() async throws -> JobRunResult {
        senderTask = Task { @MainActor [weak self] in await self?.senderLoop() }
        defer {
            senderFinished = true
            senderTask?.cancel()
            senderTask = nil
            onViewerSession?(nil)
            if let workDirectory {
                try? FileManager.default.removeItem(at: workDirectory)
            }
        }

        // Validate the specification before touching the network. Any failure
        // here is reported through /fail (claimed state still owns the lease).
        try JobValidation.validate(job: job, settings: settings, capabilities: capabilities)
        try preflightStorage()

        let work = workRoot.appendingPathComponent(job.id, isDirectory: true)
        workDirectory = work
        try? FileManager.default.removeItem(at: work)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

        if job.isWebJob {
            switch job.jobType {
            case "web_shot":
                return try await runWebShot(work: work)
            case "serve":
                return try await runServe(work: work)
            default:
                return try await runView(work: work)
            }
        }
        return try await runVideoJob(work: work)
    }

    // MARK: - Video job

    private func runVideoJob(work: URL) async throws -> JobRunResult {
        let inputName = job.input.name.isEmpty ? "input.mp4" : job.input.name
        let inputURL = work.appendingPathComponent("input." + safeExtension(inputName))
        let outputURL = work.appendingPathComponent("output.mp4")

        // Download the input. The server still shows this job as claimed
        // until we have validated the real media and acknowledged the lease.
        offer(snapshot(stage: "downloading", stageProgress: 0, overall: 0.01))
        try await FileTransferService.downloadInput(
            api: api,
            job: job,
            leaseToken: leaseToken,
            to: inputURL,
            expectedSize: job.input.sizeBytes,
            progress: { [weak self] received, total in
                Task { @MainActor [weak self] in
                    self?.noteDownload(received: received, total: total)
                }
            }
        )
        try Task.checkCancellation()

        // Verify transfer integrity.
        offer(snapshot(stage: "validating", stageProgress: 0.2, overall: 0.085))
        let downloadedSize: Int64 = {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: inputURL.path),
                  let number = attrs[.size] as? NSNumber else { return 0 }
            return number.int64Value
        }()
        guard downloadedSize == job.input.sizeBytes else {
            throw JobFailure(
                code: "INPUT_SIZE_MISMATCH",
                message: "Downloaded \(downloadedSize) bytes; the job declares \(job.input.sizeBytes).",
                retryable: true
            )
        }
        let (actualSHA, _) = try await hashFile(inputURL)
        if let expectedSHA = job.input.sha256?.lowercased(), !expectedSHA.isEmpty, actualSHA != expectedSHA {
            throw JobFailure(
                code: "INPUT_CHECKSUM_MISMATCH",
                message: "The downloaded input failed SHA-256 verification.",
                retryable: true
            )
        }
        try Task.checkCancellation()

        // Probe the actual media and build the encoding plan.
        let plan = try await EncodingPipeline.prepare(
            job: job,
            inputURL: inputURL,
            outputURL: outputURL,
            settings: settings,
            capabilities: capabilities
        )
        try Task.checkCancellation()
        offer(snapshot(stage: "validating", stageProgress: 1.0, overall: 0.09))

        // Acknowledge the lease only after both spec and media validation.
        let ack = try await api.ack(jobId: job.id, leaseToken: leaseToken)
        acked = true
        if ack.cancelRequested {
            notifyRemoteCancel()
            throw CancellationError()
        }
        try Task.checkCancellation()
        offer(snapshot(stage: "validating", stageProgress: 1.0, overall: 0.09))

        // Encode using AVAssetReader / VideoToolbox via AVAssetWriter.
        offer(snapshot(stage: "encoding", stageProgress: 0, overall: 0.10))
        let outcome: EncodingOutcome
        do {
            outcome = try await EncodingPipeline.encode(plan: plan) { [weak self] update in
                Task { @MainActor [weak self] in
                    self?.noteEncoding(update)
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as JobFailure {
            throw failure
        } catch {
            throw JobFailure(
                code: "ENCODING_FAILED",
                message: error.localizedDescription,
                retryable: false
            )
        }
        try Task.checkCancellation()

        // Verify output with AVFoundation and hash it.
        offer(snapshot(stage: "verifying", stageProgress: 0, overall: 0.90))
        try Task.checkCancellation()
        let expectation = OutputExpectation(
            codec: job.codec.lowercased(),
            width: plan.isPassthrough ? nil : plan.target.width,
            height: plan.isPassthrough ? nil : plan.target.height,
            expectedDuration: plan.durationSeconds,
            expectsAudio: plan.expectsAudio
        )
        let verified: VerifiedOutput
        do {
            verified = try await OutputVerifier.verify(outputURL: outputURL, expectation: expectation)
        } catch let failure as JobFailure {
            throw failure
        } catch {
            throw JobFailure(
                code: "OUTPUT_VERIFICATION_FAILED",
                message: error.localizedDescription,
                retryable: false
            )
        }
        let (outputSHA, outputSize) = try await hashFile(outputURL)
        guard outputSize == verified.fileSize, outputSize > 0 else {
            throw JobFailure(
                code: "OUTPUT_VERIFICATION_FAILED",
                message: "The output file changed while being verified.",
                retryable: false
            )
        }
        offer(snapshot(stage: "verifying", stageProgress: 1.0, overall: 0.92))
        try Task.checkCancellation()
        return try await deliver(
            outputURL: outputURL,
            filename: job.output.name,
            verified: verified,
            outputSHA: outputSHA,
            speed: lastEncodingSpeed
        )
    }

    // MARK: - Web screenshot

    private func runWebShot(work: URL) async throws -> JobRunResult {
        let spec = try WebShotSpec(spec: job.spec ?? [:])
        let outputURL = work.appendingPathComponent("output.\(spec.format.fileExtension)")
        offer(snapshot(stage: "loading", stageProgress: 0, overall: 0.02))
        let ack = try await api.ack(jobId: job.id, leaseToken: leaseToken)
        acked = true
        if ack.cancelRequested {
            notifyRemoteCancel()
            throw CancellationError()
        }
        let runner = WebsiteShotRunner(spec: spec)
        let result = try await runner.capture(to: outputURL) { [weak self] fraction in
            self?.noteWebShot(fraction: fraction)
        }
        let dimensions = (width: result.width, height: result.height)
        try Task.checkCancellation()
        offer(snapshot(
            stage: "verifying",
            stageProgress: 0.5,
            overall: 0.88,
            diagnostics: result.diagnostics
        ))
        let verified = try await verifyImageOutput(
            outputURL: outputURL,
            spec: spec,
            dimensions: dimensions
        )
        let (outputSHA, outputSize) = try await hashFile(outputURL)
        guard outputSize == verified.fileSize, outputSize > 0 else {
            throw JobFailure(
                code: "OUTPUT_VERIFICATION_FAILED",
                message: "The screenshot changed while being verified.",
                retryable: false
            )
        }
        offer(snapshot(stage: "verifying", stageProgress: 1.0, overall: 0.90))
        try Task.checkCancellation()
        return try await deliver(
            outputURL: outputURL,
            filename: job.output.name,
            verified: verified,
            outputSHA: outputSHA,
            speed: nil
        )
    }

    private func verifyImageOutput(
        outputURL: URL,
        spec: WebShotSpec,
        dimensions: (width: Int, height: Int)
    ) async throws -> VerifiedOutput {
        let fm = FileManager.default
        guard fm.fileExists(atPath: outputURL.path) else {
            throw JobFailure(code: "OUTPUT_MISSING", message: "The screenshot file was not written.", retryable: false)
        }
        let attrs = try? fm.attributesOfItem(atPath: outputURL.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else {
            throw JobFailure(code: "OUTPUT_EMPTY", message: "The screenshot file is empty.", retryable: false)
        }
        guard let image = UIImage(contentsOfFile: outputURL.path), let cgImage = image.cgImage else {
            throw JobFailure(
                code: "OUTPUT_UNREADABLE",
                message: "The screenshot file could not be opened.",
                retryable: false
            )
        }
        let width = cgImage.width
        let height = cgImage.height
        guard width == spec.scaledWidth, width == dimensions.width else {
            throw JobFailure(
                code: "OUTPUT_DIMENSION_MISMATCH",
                message: "Screenshot is \(width) px wide, expected \(spec.scaledWidth).",
                retryable: false
            )
        }
        if spec.fullPage {
            guard height >= spec.scaledHeight, height == dimensions.height else {
                throw JobFailure(
                    code: "OUTPUT_DIMENSION_MISMATCH",
                    message: "Full-page screenshot is \(height) px high; expected at least \(spec.scaledHeight).",
                    retryable: false
                )
            }
        } else {
            guard height == spec.scaledHeight, height == dimensions.height else {
                throw JobFailure(
                    code: "OUTPUT_DIMENSION_MISMATCH",
                    message: "Screenshot is \(height) px high, expected \(spec.scaledHeight).",
                    retryable: false
                )
            }
        }
        return VerifiedOutput(
            fileSize: size,
            durationSeconds: 0,
            width: width,
            height: height,
            videoCodec: nil,
            hasAudio: false
        )
    }

    private func noteWebShot(fraction: Double) {
        let clamped = min(1, max(0, fraction))
        if clamped <= 0.5 {
            let value = min(1, clamped / 0.5)
            offer(snapshot(stage: "loading", stageProgress: value, overall: 0.02 + 0.28 * value))
        } else {
            let value = min(1, (clamped - 0.5) / 0.5)
            offer(snapshot(stage: "capturing", stageProgress: value, overall: 0.30 + 0.55 * value))
        }
    }

    // MARK: - Local site server

    private func runServe(work: URL) async throws -> JobRunResult {
        let spec = try ServeSpec(spec: job.spec ?? [:])
        let inputURL = work.appendingPathComponent("site.zip")
        offer(snapshot(stage: "downloading", stageProgress: 0, overall: 0.01))
        try await FileTransferService.downloadInput(
            api: api,
            job: job,
            leaseToken: leaseToken,
            to: inputURL,
            expectedSize: job.input.sizeBytes,
            progress: { [weak self] received, total in
                Task { @MainActor [weak self] in
                    self?.noteDownload(received: received, total: total)
                }
            }
        )
        try Task.checkCancellation()
        offer(snapshot(stage: "validating", stageProgress: 0.1, overall: 0.085))
        let (inputSHA, inputSize) = try await hashFile(inputURL)
        guard inputSize == job.input.sizeBytes else {
            throw JobFailure(
                code: "INPUT_SIZE_MISMATCH",
                message: "The site archive is \(inputSize) bytes; the job declares \(job.input.sizeBytes).",
                retryable: true
            )
        }
        if let expected = job.input.sha256?.lowercased(), !expected.isEmpty, inputSHA != expected {
            throw JobFailure(
                code: "INPUT_CHECKSUM_MISMATCH",
                message: "The downloaded site archive failed SHA-256 verification.",
                retryable: true
            )
        }
        let siteRoot = work.appendingPathComponent("site", isDirectory: true)
        let extracted: [String]
        do {
            extracted = try await Task.detached(priority: .userInitiated) {
                try ZipExtractor.extract(zipURL: inputURL, to: siteRoot)
            }.value
        } catch let error as ZipArchiveError {
            throw error.jobFailure
        } catch {
            throw JobFailure(
                code: "ZIP_INVALID",
                message: "The site archive could not be extracted: \(error.localizedDescription)",
                retryable: false
            )
        }
        try Task.checkCancellation()
        let indexURL = siteRoot.appendingPathComponent(spec.index)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: indexURL.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            throw JobFailure(
                code: "INDEX_MISSING",
                message: "The archive does not contain '\(spec.index)' (it has \(extracted.count) files).",
                retryable: false
            )
        }
        offer(snapshot(stage: "validating", stageProgress: 1.0, overall: 0.09))
        let ack = try await api.ack(jobId: job.id, leaseToken: leaseToken)
        acked = true
        if ack.cancelRequested {
            notifyRemoteCancel()
            throw CancellationError()
        }

        let server = LocalSiteServer(root: siteRoot, index: spec.index, token: spec.token)
        defer { server.stop() }
        let startedAt = Date()
        let servedURL: URL
        do {
            servedURL = try await server.start(port: spec.port)
        } catch {
            throw JobFailure(
                code: "SITE_SERVER_FAILED",
                message: "The local site server could not start: \(error.localizedDescription)",
                retryable: true
            )
        }
        let urlText = servedURL.absoluteString
        activeServedUrl = urlText
        serveDeadline = Date().addingTimeInterval(spec.serveSeconds)
        offer(snapshot(
            stage: "serving",
            stageProgress: 0,
            overall: 0.10,
            etaSeconds: spec.serveSeconds,
            servedUrl: urlText
        ))

        while !serveStopRequested {
            try Task.checkCancellation()
            if let failure = server.failureDescription {
                throw JobFailure(
                    code: "SITE_SERVER_STOPPED",
                    message: "The local site server stopped: \(failure)",
                    retryable: false
                )
            }
            guard let deadline = serveDeadline else { break }
            if Date() >= deadline { break }
            let remaining = max(0, deadline.timeIntervalSinceNow)
            let elapsed = max(0, Date().timeIntervalSince(startedAt))
            let total = max(0.001, elapsed + remaining)
            let fraction = min(1, max(0, elapsed / total))
            offer(snapshot(
                stage: "serving",
                stageProgress: fraction,
                overall: 0.10 + 0.79 * fraction,
                etaSeconds: remaining,
                servedUrl: urlText
            ))
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        try Task.checkCancellation()

        let stoppedAt = Date()
        server.stop()
        offer(snapshot(stage: "verifying", stageProgress: 0, overall: 0.90, servedUrl: urlText))
        let logData: Data
        do {
            logData = try server.accessLogData(
                servedURL: servedURL,
                startedAt: startedAt,
                stoppedAt: stoppedAt
            )
        } catch {
            throw JobFailure(
                code: "ACCESS_LOG_FAILED",
                message: "The access log could not be written: \(error.localizedDescription)",
                retryable: false
            )
        }
        let outputURL = work.appendingPathComponent("access.json")
        do {
            try logData.write(to: outputURL, options: .atomic)
        } catch {
            throw JobFailure(
                code: "OUTPUT_WRITE_FAILED",
                message: "The access log could not be saved: \(error.localizedDescription)",
                retryable: false
            )
        }
        let (outputSHA, outputSize) = try await hashFile(outputURL)
        guard outputSize > 0 else {
            throw JobFailure(code: "OUTPUT_EMPTY", message: "The access log is empty.", retryable: false)
        }
        offer(snapshot(stage: "verifying", stageProgress: 1.0, overall: 0.91, servedUrl: urlText))
        try Task.checkCancellation()
        let verified = VerifiedOutput(
            fileSize: outputSize,
            durationSeconds: max(0, stoppedAt.timeIntervalSince(startedAt)),
            width: 0,
            height: 0,
            videoCodec: nil,
            hasAudio: false
        )
        return try await deliver(
            outputURL: outputURL,
            filename: job.output.name,
            verified: verified,
            outputSHA: outputSHA,
            speed: nil
        )
    }

    // MARK: - Live view

    private func runView(work: URL) async throws -> JobRunResult {
        let spec = try ViewSpec(spec: job.spec ?? [:])
        offer(snapshot(stage: "loading", stageProgress: 0, overall: 0.02))
        let ack = try await api.ack(jobId: job.id, leaseToken: leaseToken)
        acked = true
        if ack.cancelRequested {
            notifyRemoteCancel()
            throw CancellationError()
        }
        let shotsDirectory = work.appendingPathComponent("shots", isDirectory: true)
        try FileManager.default.createDirectory(at: shotsDirectory, withIntermediateDirectories: true)
        let session = SiteViewerSession(url: spec.url, shotsDirectory: shotsDirectory)
        onViewerSession?(session)
        offer(snapshot(stage: "viewing", stageProgress: 0, overall: 0.10))
        let shots = await session.waitForFinish()
        onViewerSession?(nil)
        try Task.checkCancellation()
        offer(snapshot(stage: "verifying", stageProgress: 0, overall: 0.85))

        let manifest = session.makeManifest()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let manifestData: Data
        do {
            manifestData = try encoder.encode(manifest)
        } catch {
            throw JobFailure(
                code: "OUTPUT_WRITE_FAILED",
                message: "The view manifest could not be encoded.",
                retryable: false
            )
        }
        var zipEntries: [ZipEntry] = [ZipEntry(name: "manifest.json", data: manifestData)]
        for (index, shotURL) in shots.enumerated() {
            guard let data = try? Data(contentsOf: shotURL) else {
                throw JobFailure(
                    code: "OUTPUT_MISSING",
                    message: "Screenshot \(index + 1) could not be read.",
                    retryable: false
                )
            }
            zipEntries.append(
                ZipEntry(name: String(format: "shots/%03d.png", index + 1), data: data)
            )
        }
        let outputURL = work.appendingPathComponent("output.zip")
        do {
            try await Task.detached(priority: .userInitiated) {
                try ZipWriter.write(entries: zipEntries, to: outputURL)
            }.value
        } catch let error as ZipArchiveError {
            throw error.jobFailure
        } catch {
            throw JobFailure(
                code: "OUTPUT_WRITE_FAILED",
                message: "The screenshot ZIP could not be written: \(error.localizedDescription)",
                retryable: false
            )
        }
        offer(snapshot(stage: "verifying", stageProgress: 0.5, overall: 0.88))
        let (outputSHA, outputSize) = try await hashFile(outputURL)
        guard outputSize > 0 else {
            throw JobFailure(code: "OUTPUT_EMPTY", message: "The screenshot ZIP is empty.", retryable: false)
        }
        // Read the archive we just wrote back to be sure it is a valid ZIP.
        do {
            try await Task.detached(priority: .userInitiated) {
                let check = FileManager.default.temporaryDirectory
                    .appendingPathComponent("rendernode-zipcheck-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: check) }
                _ = try ZipExtractor.extract(zipURL: outputURL, to: check)
            }.value
        } catch let error as ZipArchiveError {
            throw error.jobFailure
        } catch {
            throw JobFailure(
                code: "OUTPUT_VERIFICATION_FAILED",
                message: "The screenshot ZIP could not be read back.",
                retryable: false
            )
        }
        offer(snapshot(stage: "verifying", stageProgress: 1.0, overall: 0.90))
        try Task.checkCancellation()
        let verified = VerifiedOutput(
            fileSize: outputSize,
            durationSeconds: 0,
            width: 0,
            height: 0,
            videoCodec: nil,
            hasAudio: false
        )
        return try await deliver(
            outputURL: outputURL,
            filename: job.output.name,
            verified: verified,
            outputSHA: outputSHA,
            speed: nil
        )
    }

    // MARK: - Shared upload + completion

    private func deliver(
        outputURL: URL,
        filename: String,
        verified: VerifiedOutput,
        outputSHA: String,
        speed: Double?
    ) async throws -> JobRunResult {
        // Upload in chunks. The transfer layer resumes missing chunks if a
        // previous response was lost.
        let uploadId = try await FileTransferService.uploadOutput(
            api: api,
            jobId: job.id,
            leaseToken: leaseToken,
            filename: filename,
            fileURL: outputURL,
            sizeBytes: verified.fileSize,
            sha256: outputSHA,
            progress: { [weak self] received, total in
                Task { @MainActor [weak self] in
                    self?.noteUpload(received: received, total: total)
                }
            },
            isCancelled: { Task.isCancelled }
        )
        try Task.checkCancellation()
        offer(snapshot(
            stage: "uploading",
            stageProgress: 1.0,
            overall: 0.999,
            uploadedBytes: verified.fileSize,
            outputBytes: verified.fileSize
        ))
        await waitForProgressFlush()
        try Task.checkCancellation()

        // Complete only after the server has verified the upload.
        let summary = try await api.complete(jobId: job.id, leaseToken: leaseToken, outputUploadId: uploadId)
        guard summary.state == "completed" else {
            throw JobFailure(
                code: "JOB_NOT_COMPLETED",
                message: "The server reported '\(summary.state)' instead of completed.",
                retryable: false
            )
        }
        return JobRunResult(
            summary: summary,
            verified: verified,
            outputSHA256: outputSHA,
            encodingSpeed: speed
        )
    }

    private func hashFile(_ url: URL) async throws -> (String, Int64) {
        try await Task.detached(priority: .userInitiated) {
            try SHA256Accumulator.hex(ofFileAt: url)
        }.value
    }

    // MARK: - Progress snapshots

    private func snapshot(
        stage: String,
        stageProgress: Double,
        overall: Double,
        encodedSeconds: Double? = nil,
        totalSeconds: Double? = nil,
        speed: Double? = nil,
        etaSeconds: Double? = nil,
        uploadedBytes: Int64? = nil,
        outputBytes: Int64? = nil,
        servedUrl: String? = nil,
        diagnostics: [String: JSONValue]? = nil
    ) -> JobProgressSnapshot {
        JobProgressSnapshot(
            stage: stage,
            stageProgress: min(1, max(0, stageProgress)),
            overall: min(1, max(0, overall)),
            encodedSeconds: encodedSeconds,
            totalSeconds: totalSeconds,
            speed: speed,
            etaSeconds: etaSeconds,
            uploadedBytes: uploadedBytes,
            outputBytes: outputBytes,
            servedUrl: servedUrl ?? activeServedUrl,
            diagnostics: diagnostics
        )
    }

    private func offer(_ snapshot: JobProgressSnapshot) {
        pendingSnapshot = snapshot
        onProgress?(snapshot)
    }

    private func noteDownload(received: Int64, total: Int64) {
        guard total > 0 else { return }
        let fraction = min(1, max(0, Double(received) / Double(total)))
        offer(snapshot(stage: "downloading", stageProgress: fraction, overall: 0.01 + 0.07 * fraction))
    }

    private func noteEncoding(_ update: EncodingProgressUpdate) {
        guard update.totalSeconds > 0 else { return }
        let fraction = min(1, max(0, update.mediaSeconds / update.totalSeconds))
        lastEncodingSpeed = update.speed
        offer(
            snapshot(
                stage: "encoding",
                stageProgress: fraction,
                overall: 0.10 + 0.80 * fraction,
                encodedSeconds: update.mediaSeconds,
                totalSeconds: update.totalSeconds,
                speed: update.speed,
                etaSeconds: update.etaSeconds
            )
        )
    }

    private func noteUpload(received: Int64, total: Int64) {
        guard total > 0 else { return }
        let fraction = min(1, max(0, Double(received) / Double(total)))
        offer(
            snapshot(
                stage: "uploading",
                stageProgress: fraction,
                overall: 0.92 + 0.079 * fraction,
                uploadedBytes: received,
                outputBytes: total
            )
        )
    }

    // MARK: - Progress sender

    private func senderLoop() async {
        while !Task.isCancelled && !senderFinished {
            if acked, let snapshot = pendingSnapshot, snapshot != lastSentSnapshot {
                pendingSnapshot = nil
                lastSentSnapshot = snapshot
                await sendProgress(snapshot)
            }
            try? await Task.sleep(nanoseconds: 350_000_000)
        }
    }

    private func waitForProgressFlush() async {
        guard acked else { return }
        if let target = pendingSnapshot {
            pendingSnapshot = nil
            if target != lastSentSnapshot {
                lastSentSnapshot = target
                await sendProgress(target)
            }
            return
        }
        // Let the sender loop deliver the latest stage progress briefly, but do
        // not hold completion hostage to a slow progress request.
        for _ in 0..<8 {
            if pendingSnapshot == nil { break }
            try? await Task.sleep(nanoseconds: 60_000_000)
        }
    }

    private func sendProgress(_ snapshot: JobProgressSnapshot) async {
        do {
            let response = try await api.progress(
                jobId: job.id,
                leaseToken: leaseToken,
                body: snapshot.request()
            )
            if let deadline = response.serveDeadline, let parsed = Format.parseDate(deadline) {
                serveDeadline = parsed
            }
            if response.serveStopRequested == true {
                serveStopRequested = true
            }
            if response.cancelRequested {
                notifyRemoteCancel()
            }
        } catch is CancellationError {
            return
        } catch let error as APIError {
            if error.isLeaseLost {
                notifyLeaseLost()
            }
            // Other progress errors are transient and must not fail the job;
            // the heartbeat loop and later calls will surface real disconnects.
        } catch {
            // ignore transient progress failures
        }
    }

    private func notifyRemoteCancel() {
        guard !remoteCancelNotified else { return }
        remoteCancelNotified = true
        onRemoteCancel?()
    }

    private func notifyLeaseLost() {
        guard !leaseLostNotified else { return }
        leaseLostNotified = true
        onLeaseLost?()
    }

    // MARK: - Helpers

    private func preflightStorage() throws {
        let required = AppSettings.requiredWorkingBytes(inputBytes: job.input.sizeBytes)
        let free = environment.freeDiskBytes
        guard free > 0 else { return }
        guard free >= required else {
            throw JobFailure(
                code: "INSUFFICIENT_STORAGE",
                message: "Not enough free storage: \(Format.bytes(free)) free, about \(Format.bytes(required)) needed for this job.",
                retryable: false
            )
        }
    }

    private func safeExtension(_ filename: String) -> String {
        let ext = (filename as NSString).pathExtension.lowercased()
        let allowed = ext.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        let cleaned = String(String.UnicodeScalarView(allowed)).prefix(8)
        return cleaned.isEmpty ? "mp4" : String(cleaned)
    }
}
