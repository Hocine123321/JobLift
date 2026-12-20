import Foundation
import AVFoundation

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
            outputBytes: outputBytes
        )
    }
}

struct JobRunResult {
    let summary: JobSummary
    let verified: VerifiedOutput
    let outputSHA256: String
    let encodingSpeed: Double?
}

/// Executes one leased job end to end: validate spec, download, probe, ack,
/// encode, verify, upload, complete. Never reports success without a completed
/// server response and a verified local artifact.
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
        let startedExecution = Date()
        senderTask = Task { @MainActor [weak self] in await self?.senderLoop() }
        defer {
            senderFinished = true
            senderTask?.cancel()
            senderTask = nil
            if let workDirectory {
                try? FileManager.default.removeItem(at: workDirectory)
            }
        }

        // 1. Validate the job specification before touching the network. Any
        // failure here is reported through /fail (claimed state still owns the lease).
        try JobValidation.validate(job: job, settings: settings, capabilities: capabilities)
        try preflightStorage()

        let inputName = job.input.name.isEmpty ? "input.mp4" : job.input.name
        let work = workRoot.appendingPathComponent(job.id, isDirectory: true)
        workDirectory = work
        try? FileManager.default.removeItem(at: work)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let inputURL = work.appendingPathComponent("input." + safeExtension(inputName))
        let outputURL = work.appendingPathComponent("output.mp4")

        // 2. Download the input. The server still shows this job as claimed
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

        // 3. Verify transfer integrity.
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
        let (actualSHA, _) = try await Task.detached(priority: .userInitiated) {
            try SHA256Accumulator.hex(ofFileAt: inputURL)
        }.value
        if let expectedSHA = job.input.sha256?.lowercased(), !expectedSHA.isEmpty, actualSHA != expectedSHA {
            throw JobFailure(
                code: "INPUT_CHECKSUM_MISMATCH",
                message: "The downloaded input failed SHA-256 verification.",
                retryable: true
            )
        }
        try Task.checkCancellation()

        // 4. Probe the actual media and build the encoding plan. This is the
        // second half of "validate before accepting".
        let plan = try await EncodingPipeline.prepare(
            job: job,
            inputURL: inputURL,
            outputURL: outputURL,
            settings: settings,
            capabilities: capabilities
        )
        try Task.checkCancellation()
        offer(snapshot(stage: "validating", stageProgress: 1.0, overall: 0.09))

        // 5. Acknowledge the lease only after both spec and media validation.
        let ack = try await api.ack(jobId: job.id, leaseToken: leaseToken)
        acked = true
        if ack.cancelRequested {
            notifyRemoteCancel()
            throw CancellationError()
        }
        // The ack response extends the lease; refresh our copy of the cancel flag.
        try Task.checkCancellation()
        offer(snapshot(stage: "validating", stageProgress: 1.0, overall: 0.09))

        // 6. Encode using AVAssetReader / VideoToolbox via AVAssetWriter.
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

        // 7. Verify output with AVFoundation and hash it.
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
        let (outputSHA, outputSize) = try await Task.detached(priority: .userInitiated) {
            try SHA256Accumulator.hex(ofFileAt: outputURL)
        }.value
        guard outputSize == verified.fileSize, outputSize > 0 else {
            throw JobFailure(
                code: "OUTPUT_VERIFICATION_FAILED",
                message: "The output file changed while being verified.",
                retryable: false
            )
        }
        offer(snapshot(stage: "verifying", stageProgress: 1.0, overall: 0.92))
        try Task.checkCancellation()

        // 8. Upload in chunks. The transfer layer resumes missing chunks if a
        // previous response was lost.
        let uploadId = try await FileTransferService.uploadOutput(
            api: api,
            jobId: job.id,
            leaseToken: leaseToken,
            filename: job.output.name,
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
        offer(snapshot(stage: "uploading", stageProgress: 1.0, overall: 0.999, uploadedBytes: verified.fileSize, outputBytes: verified.fileSize))
        await waitForProgressFlush()
        try Task.checkCancellation()

        // 9. Complete only after the server has verified the upload.
        let summary = try await api.complete(jobId: job.id, leaseToken: leaseToken, outputUploadId: uploadId)
        guard summary.state == "completed" else {
            throw JobFailure(
                code: "JOB_NOT_COMPLETED",
                message: "The server reported '\(summary.state)' instead of completed.",
                retryable: false
            )
        }
        _ = startedExecution
        return JobRunResult(
            summary: summary,
            verified: verified,
            outputSHA256: outputSHA,
            encodingSpeed: lastEncodingSpeed
        )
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
        outputBytes: Int64? = nil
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
            outputBytes: outputBytes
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
