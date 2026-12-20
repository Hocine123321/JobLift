import ActivityKit
import Combine
import Foundation

/// Keeps one Live Activity in step with the job this iPhone is really running.
///
/// Nothing here is simulated: every update is built from the worker's own job
/// and progress snapshot, and the activity is ended with the recorded outcome.
/// If iOS suspends the app, the stale date marks the activity as out of date
/// instead of pretending the encode is still advancing.
@MainActor
final class LiveActivityManager: ObservableObject {
    private let engine: WorkerEngine
    private let settings: AppSettings
    private let environment: EnvironmentMonitor
    private let history: JobHistoryStore

    private var activity: Activity<JobActivityAttributes>?
    private var lastState: JobActivityAttributes.ContentState?
    private var lastUpdate: Date = .distantPast
    private var cancellables = Set<AnyCancellable>()
    private var started = false

    init(
        engine: WorkerEngine,
        settings: AppSettings,
        environment: EnvironmentMonitor,
        history: JobHistoryStore
    ) {
        self.engine = engine
        self.settings = settings
        self.environment = environment
        self.history = history
    }

    func start() {
        guard !started else { return }
        started = true

        // A previous process may have been killed mid-job; its activity has no
        // live worker behind it anymore.
        endLeftovers()

        engine.$currentJob
            .sink { [weak self] job in
                Task { @MainActor [weak self] in self?.jobChanged(job) }
            }
            .store(in: &cancellables)

        engine.$progress
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.progressChanged() }
            }
            .store(in: &cancellables)

        engine.$lastFinishSignal
            .compactMap { $0 }
            .sink { [weak self] signal in
                Task { @MainActor [weak self] in self?.jobFinished(signal) }
            }
            .store(in: &cancellables)

        settings.$liveActivityEnabled
            .removeDuplicates()
            .sink { [weak self] enabled in
                Task { @MainActor [weak self] in self?.enabledChanged(enabled) }
            }
            .store(in: &cancellables)
    }

    // MARK: - Events

    private func enabledChanged(_ enabled: Bool) {
        guard enabled else {
            endActivity(dismissal: .immediate)
            return
        }
        if let job = engine.currentJob, activity == nil {
            jobChanged(job)
        }
    }

    private func jobChanged(_ job: LeaseJob?) {
        guard let job else { return }
        guard settings.liveActivityEnabled, ActivityAuthorizationInfo().areActivitiesEnabled else { return }

        if let activity, activity.attributes.jobId == job.id {
            publish(force: true)
            return
        }

        // A new job: retire whatever was on screen first.
        endActivity(dismissal: .immediate)

        let attributes = JobActivityAttributes(
            jobId: job.id,
            fileName: job.output.name,
            codec: job.codec.uppercased(),
            resolution: job.resolution,
            jobType: job.jobType
        )
        let state = liveState(progress: engine.progress)
        do {
            activity = try Activity.request(
                attributes: attributes,
                content: ActivityContent(state: state, staleDate: staleDate()),
                pushType: nil
            )
            lastState = state
            lastUpdate = Date()
        } catch {
            activity = nil
        }
    }

    private func progressChanged() {
        guard activity != nil else { return }
        publish(force: false)
    }

    private func jobFinished(_ signal: JobFinishSignal) {
        guard let activity else { return }
        let phase = JobActivityAttributes.ContentState.Phase(recordState: signal.state)
        let record = history.records.first(where: { $0.jobId == signal.jobId })
        let previous = lastState

        let state = JobActivityAttributes.ContentState(
            phase: phase,
            overall: phase == .completed ? 1 : min(1, max(0, previous?.overall ?? 0)),
            encodedSeconds: previous?.encodedSeconds,
            totalSeconds: previous?.totalSeconds,
            speed: previous?.speed,
            etaSeconds: nil,
            note: finishNote(phase: phase, record: record),
            updatedAt: Date()
        )
        self.activity = nil
        lastState = state

        let linger: TimeInterval
        switch phase {
        case .completed: linger = 10
        default: linger = 14
        }
        let dismissal = ActivityUIDismissalPolicy.after(Date().addingTimeInterval(linger))
        Task { await activity.end(ActivityContent(state: state, staleDate: nil), dismissalPolicy: dismissal) }
    }

    // MARK: - Content

    private func publish(force: Bool) {
        guard let activity, engine.currentJob != nil else { return }
        let state = liveState(progress: engine.progress)
        let now = Date()
        if !force {
            guard now.timeIntervalSince(lastUpdate) >= 1.0 else { return }
            guard differs(state, from: lastState) else { return }
        }
        lastUpdate = now
        lastState = state
        Task { await activity.update(ActivityContent(state: state, staleDate: staleDate())) }
    }

    private func liveState(progress: JobProgressSnapshot?) -> JobActivityAttributes.ContentState {
        let phase = progress.map { JobActivityAttributes.ContentState.Phase(stage: $0.stage) } ?? .receiving
        return JobActivityAttributes.ContentState(
            phase: phase,
            overall: min(1, max(0, progress?.overall ?? 0)),
            encodedSeconds: progress?.encodedSeconds,
            totalSeconds: progress?.totalSeconds,
            speed: progress?.speed,
            etaSeconds: progress?.etaSeconds,
            note: environmentNote(),
            updatedAt: Date()
        )
    }

    private func environmentNote() -> String? {
        switch environment.thermalState {
        case .critical:
            return "Thermal pressure · critical"
        case .serious:
            return "Thermal pressure · serious"
        default:
            break
        }
        if environment.lowPowerMode { return "Low Power Mode" }
        if settings.isBatteryLow(battery: environment.batteryLevel, charging: environment.isCharging) {
            return "Low battery"
        }
        return nil
    }

    private func finishNote(
        phase: JobActivityAttributes.ContentState.Phase,
        record: JobHistoryRecord?
    ) -> String? {
        switch phase {
        case .completed:
            if let bytes = record?.outputBytes, bytes > 0 {
                return "\(JobActivityFormat.bytes(bytes)) returned"
            }
            return nil
        case .failed:
            return record?.errorMessage ?? record?.errorCode ?? "The encode failed"
        case .interrupted:
            return record?.errorMessage ?? record?.errorCode ?? "Released back to the PC"
        case .canceled:
            return "Canceled"
        default:
            return nil
        }
    }

    private func differs(
        _ new: JobActivityAttributes.ContentState,
        from old: JobActivityAttributes.ContentState?
    ) -> Bool {
        guard let old else { return true }
        if old.phase != new.phase { return true }
        if old.note != new.note { return true }
        if abs(old.overall - new.overall) >= 0.005 { return true }
        if old.encodedSeconds != new.encodedSeconds { return true }
        if old.speed != new.speed { return true }
        if old.etaSeconds != new.etaSeconds { return true }
        return false
    }

    // MARK: - Lifecycle helpers

    private func staleDate() -> Date {
        Date().addingTimeInterval(90)
    }

    private func endActivity(dismissal: ActivityUIDismissalPolicy) {
        guard let activity else { return }
        self.activity = nil
        Task { await activity.end(nil, dismissalPolicy: dismissal) }
    }

    /// Ends activities left behind by an earlier process. Their worker is gone,
    /// so nothing would ever update them again.
    private func endLeftovers() {
        for leftover in Activity<JobActivityAttributes>.activities {
            Task { await leftover.end(nil, dismissalPolicy: .immediate) }
        }
    }
}
