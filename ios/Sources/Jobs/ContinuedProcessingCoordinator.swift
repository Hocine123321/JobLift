import BackgroundTasks
import UIKit

/// Runs a job as an iOS 26 continued-processing task so the system keeps this
/// iPhone encoding after the app moves to the background.
///
/// This is the supported route (WWDC25 "Finish tasks in the background"): the
/// task must be submitted from the foreground, the system shows its own Live
/// Activity with the title, subtitle and progress, and a person can cancel it
/// there. iOS can still end the task under resource pressure and favours ending
/// tasks that stop reporting progress. The silent audio keeper stays as the
/// fallback for jobs claimed while the app is already in the background.
@MainActor
final class ContinuedProcessingCoordinator {
    /// Called when iOS ends the task while the app is still in the background:
    /// the worker releases the job rather than pretending it still runs.
    var onExpire: (() -> Void)?

    private var session: AnyObject?

    /// True while iOS has accepted a continued-processing task for the job.
    var isRunning: Bool { session != nil }

    /// Registers a handler and submits a request for a job started in the
    /// foreground. Does nothing on iOS before 26.
    func jobStarted(_ job: LeaseJob, progress: JobProgressSnapshot?) {
        guard session == nil else { return }
        if #available(iOS 26.0, *) {
            let session = Session(onExpire: { [weak self] in
                self?.session = nil
                self?.onExpire?()
            })
            if session.start(job: job, progress: progress) {
                self.session = session
            }
        }
    }

    func update(progress: JobProgressSnapshot?) {
        guard let session else { return }
        if #available(iOS 26.0, *), let session = session as? Session {
            session.update(progress: progress)
        }
    }

    func jobFinished(state: String) {
        guard let session else { return }
        self.session = nil
        if #available(iOS 26.0, *), let session = session as? Session {
            session.finish(state: state)
        }
    }

    func stop() {
        guard let session else { return }
        self.session = nil
        if #available(iOS 26.0, *), let session = session as? Session {
            session.cancel()
        }
    }

    // MARK: - Shared rules

    nonisolated static let progressUnits: Int64 = 1_000

    /// Whole progress units for an overall fraction, clamped to 0–1000.
    nonisolated static func units(for overall: Double) -> Int64 {
        guard overall.isFinite else { return 0 }
        return min(progressUnits, max(0, Int64((overall * Double(progressUnits)).rounded())))
    }

    /// Human stage label shown in the system activity.
    nonisolated static func stageLabel(for stage: String) -> String {
        switch stage {
        case "downloading": return "Receiving input"
        case "loading": return "Loading page"
        case "capturing": return "Capturing"
        case "validating": return "Validating media"
        case "serving": return "Serving site"
        case "viewing": return "Viewing page"
        case "encoding": return "Encoding"
        case "verifying": return "Verifying output"
        case "uploading": return "Uploading output"
        case "completed": return "Completed"
        default: return stage.capitalized
        }
    }
}

@available(iOS 26.0, *)
@MainActor
private final class Session {
    private let onExpire: () -> Void
    private var task: BGContinuedProcessingTask?
    private var identifier: String?
    private var shownPercent = -1
    private var shownStage = ""
    private var fileName = ""

    init(onExpire: @escaping () -> Void) {
        self.onExpire = onExpire
    }

    /// Registers the handler and submits the request. False when iOS did not
    /// accept it, so the caller keeps the silent audio fallback.
    func start(job: LeaseJob, progress: JobProgressSnapshot?) -> Bool {
        guard let bundleId = Bundle.main.bundleIdentifier else { return false }
        let identifier = "\(bundleId).continuedProcessingTask.\(job.id.prefix(8))\(UUID().uuidString.prefix(4))"
        let request = BGContinuedProcessingTaskRequest(
            identifier: identifier,
            title: "JobLift · \(ContinuedProcessingCoordinator.stageLabel(for: progress?.stage ?? "downloading"))",
            subtitle: job.output.name
        )
        request.strategy = .queue
        fileName = job.output.name

        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { [weak self] bgTask in
            Task { @MainActor [weak self] in self?.launched(bgTask, progress: progress) }
        }

        do {
            try BGTaskScheduler.shared.submit(request)
            self.identifier = identifier
            return true
        } catch {
            // Unavailable, not permitted, or too many pending tasks.
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
            return false
        }
    }

    func update(progress: JobProgressSnapshot?) {
        guard let progress else { return }
        let percent = Int((min(1, max(0, progress.overall)) * 100).rounded())
        guard let task else {
            shownPercent = -1
            shownStage = ""
            return
        }
        task.progress.totalUnitCount = ContinuedProcessingCoordinator.progressUnits
        task.progress.completedUnitCount = ContinuedProcessingCoordinator.units(for: progress.overall)
        guard percent != shownPercent || progress.stage != shownStage else { return }
        shownPercent = percent
        shownStage = progress.stage
        task.updateTitle(
            "JobLift · \(ContinuedProcessingCoordinator.stageLabel(for: progress.stage))",
            subtitle: "\(fileName) · \(percent)%"
        )
    }

    func finish(state: String) {
        guard let task else { return }
        self.task = nil
        identifier = nil
        task.expirationHandler = nil
        task.setTaskCompleted(success: state == "completed")
    }

    func cancel() {
        let pending = identifier
        if let task {
            self.task = nil
            task.expirationHandler = nil
            task.setTaskCompleted(success: false)
        }
        identifier = nil
        if let pending {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: pending)
        }
    }

    private func launched(_ bgTask: BGTask, progress: JobProgressSnapshot?) {
        guard let continued = bgTask as? BGContinuedProcessingTask else {
            bgTask.setTaskCompleted(success: false)
            return
        }
        task = continued
        continued.progress.totalUnitCount = ContinuedProcessingCoordinator.progressUnits
        continued.expirationHandler = { [weak self] in
            Task { @MainActor [weak self] in self?.expired() }
        }
        update(progress: progress)
    }

    private func expired() {
        guard let task else { return }
        self.task = nil
        identifier = nil
        task.expirationHandler = nil
        if UIApplication.shared.applicationState == .active {
            // Back in the foreground: the encode keeps running without a task.
            task.setTaskCompleted(success: true)
            return
        }
        // iOS ended the task under system conditions or a person's cancel.
        onExpire()
        task.setTaskCompleted(success: false)
    }
}
