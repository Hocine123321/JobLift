import Foundation
import Combine

struct JobHistoryRecord: Codable, Identifiable, Equatable {
    let jobId: String
    var name: String
    var codec: String
    var resolution: String
    var state: String            // completed, failed, canceled, interrupted
    var inputBytes: Int64
    var outputBytes: Int64
    var durationSeconds: Double
    var speed: Double?
    var errorCode: String?
    var errorMessage: String?
    var finishedAt: Date
    var retryOf: String?
    var jobType: String?

    var id: String { jobId }

    var webKind: WebJobKind? {
        jobType.flatMap(WebJobKind.init(rawValue:))
    }

    var isWebJob: Bool { webKind != nil }

    var kindLabel: String { webKind?.shortTitle ?? codec.uppercased() }

    var detailText: String { webKind?.title ?? resolution }

    var stateLabel: String {
        switch state {
        case "completed": return "Completed"
        case "failed": return "Failed"
        case "canceled": return "Canceled"
        case "interrupted": return "Interrupted"
        default: return state.capitalized
        }
    }

    var isSuccess: Bool { state == "completed" }
}

/// Local, durable job history. The PC server remains authoritative while
/// connected; this store also keeps outcomes that only the phone knows about
/// (for example an app suspension interruption).
@MainActor
final class JobHistoryStore: ObservableObject {
    @Published private(set) var records: [JobHistoryRecord] = []

    private let storeURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init(storeURL: URL? = nil) {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let directory = base.appendingPathComponent("RenderNode", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.storeURL = storeURL ?? directory.appendingPathComponent("history.json")
        encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        load()
    }

    var completedCount: Int {
        records.filter { $0.state == "completed" }.count
    }

    var failedCount: Int {
        records.filter { $0.state == "failed" }.count
    }

    var totalProcessedBytes: Int64 {
        records.filter { $0.state == "completed" }
            .reduce(Int64(0)) { $0 + ($1.outputBytes > 0 ? $1.outputBytes : $1.inputBytes) }
    }

    func record(
        jobId: String,
        name: String,
        codec: String,
        resolution: String,
        state: String,
        inputBytes: Int64,
        outputBytes: Int64,
        durationSeconds: Double,
        speed: Double? = nil,
        errorCode: String? = nil,
        errorMessage: String? = nil,
        retryOf: String? = nil,
        jobType: String? = nil,
        finishedAt: Date = Date()
    ) {
        let record = JobHistoryRecord(
            jobId: jobId,
            name: name,
            codec: codec,
            resolution: resolution,
            state: state,
            inputBytes: inputBytes,
            outputBytes: outputBytes,
            durationSeconds: durationSeconds,
            speed: speed,
            errorCode: errorCode,
            errorMessage: errorMessage,
            finishedAt: finishedAt,
            retryOf: retryOf,
            jobType: jobType
        )
        if let index = records.firstIndex(where: { $0.jobId == jobId }) {
            records[index] = record
        } else {
            records.append(record)
        }
        records.sort { $0.finishedAt > $1.finishedAt }
        save()
    }

    func record(from job: LeaseJob, state: String, outputBytes: Int64, durationSeconds: Double, speed: Double?, error: JobFailure? = nil) {
        record(
            jobId: job.id,
            name: job.output.name,
            codec: job.codec,
            resolution: job.resolution,
            state: state,
            inputBytes: job.input.sizeBytes,
            outputBytes: outputBytes,
            durationSeconds: durationSeconds,
            speed: speed,
            errorCode: error?.code,
            errorMessage: error?.message,
            jobType: job.jobType
        )
    }

    /// Merge terminal jobs from the PC so jobs completed before a reinstall (or
    /// with a lost completion response) still appear in history.
    func merge(serverJobs: [JobSummary]) {
        var changed = false
        for job in serverJobs where job.isTerminal {
            let existing = records.first(where: { $0.jobId == job.id })
            if let existing, existing.state == job.state, existing.outputBytes == (job.output?.sizeBytes ?? existing.outputBytes) {
                continue
            }
            let record = JobHistoryRecord(
                jobId: job.id,
                name: job.output?.name ?? job.input?.name ?? job.id,
                codec: job.codec ?? "—",
                resolution: job.resolution ?? "—",
                state: job.state,
                inputBytes: job.input?.sizeBytes ?? 0,
                outputBytes: job.output?.sizeBytes ?? 0,
                durationSeconds: {
                    guard let start = Format.parseDate(job.startedAt),
                          let end = Format.parseDate(job.completedAt) else { return 0 }
                    return max(0, end.timeIntervalSince(start))
                }(),
                speed: job.speed,
                errorCode: job.error?.code,
                errorMessage: job.error?.message,
                finishedAt: Format.parseDate(job.completedAt) ?? Format.parseDate(job.updatedAt) ?? Date(),
                retryOf: job.retryOf,
                jobType: job.jobType
            )
            if let index = records.firstIndex(where: { $0.jobId == job.id }) {
                records[index] = record
            } else {
                records.append(record)
            }
            changed = true
        }
        if changed {
            records.sort { $0.finishedAt > $1.finishedAt }
            save()
        }
    }

    func remove(jobId: String) {
        records.removeAll { $0.jobId == jobId }
        save()
    }

    func clearFailedAndCanceled() {
        records.removeAll { $0.state == "failed" || $0.state == "canceled" || $0.state == "interrupted" }
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: storeURL) else { return }
        if let decoded = try? decoder.decode([JobHistoryRecord].self, from: data) {
            records = decoded.sorted { $0.finishedAt > $1.finishedAt }
        }
    }

    private func save() {
        guard let data = try? encoder.encode(records) else { return }
        do {
            try data.write(to: storeURL, options: .atomic)
        } catch {
            // History is best-effort; a failed write must never fail a job.
        }
    }
}
