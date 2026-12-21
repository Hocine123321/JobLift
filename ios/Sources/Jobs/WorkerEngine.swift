import Foundation
import UIKit
import Combine

/// Emitted once when a job really leaves this worker. The UI uses it for
/// haptic feedback, so feedback maps to an actual outcome and never to a
/// progress tick.
struct JobFinishSignal: Equatable {
    let jobId: String
    let state: String
    let at: Date
}

/// The iPhone worker state machine.
///
/// It owns the connection lifecycle, heartbeat, job polling and one JobRunner at
/// a time. The PC remains the scheduler; this type only claims work when the
/// phone is genuinely able to do it (paired, on the allowed network, cool enough,
/// charged enough, with storage and auto-accept enabled).
@MainActor
final class WorkerEngine: ObservableObject {
    @Published private(set) var runState: WorkerRunState = .disconnected
    @Published private(set) var currentJob: LeaseJob?
    @Published private(set) var progress: JobProgressSnapshot?
    @Published private(set) var jobs: [JobSummary] = []
    /// Set while a live-view job is waiting for a person to capture and finish.
    @Published var viewerSession: SiteViewerSession?
    @Published private(set) var capabilities: WorkerCapabilities?
    @Published private(set) var lastHeartbeat: Date?
    @Published private(set) var lastError: String?
    @Published private(set) var serverInfo: ServerInfo?
    @Published private(set) var acceptingJobs: Bool = false
    @Published private(set) var manualPause: Bool = false
    @Published private(set) var registrationNeeded: Bool = true
    @Published private(set) var lastJobFinishedAt: Date?
    @Published private(set) var lastFinishSignal: JobFinishSignal?
    /// True while the silent audio loop is keeping the app alive in the background.
    @Published private(set) var backgroundKeepAliveActive: Bool = false

    private enum AbortReason {
        case userCancel
        case remoteCancel
        case leaseLost
        case thermal
        case lowPower
        case background
    }

    private let connection: ConnectionManager
    private let settings: AppSettings
    private let environment: EnvironmentMonitor
    private let history: JobHistoryStore
    private let backgroundKeeper = BackgroundKeeper()
    /// Runs a foreground-started job as an iOS 26 continued-processing task.
    /// The silent audio keeper above stays the fallback for jobs claimed while
    /// the app is already in the background.
    private let continuedProcessing = ContinuedProcessingCoordinator()

    private var pollTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var listTask: Task<Void, Never>?
    private var monitorTask: Task<Void, Never>?
    private var jobTask: Task<Void, Never>?
    private var currentRunner: JobRunner?
    private var cancelReason: AbortReason?
    private var leaseLost = false
    private var started = false
    private var isInBackground = false
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var pollBackoff: Double = 1

    init(
        connection: ConnectionManager,
        settings: AppSettings,
        environment: EnvironmentMonitor,
        history: JobHistoryStore
    ) {
        self.connection = connection
        self.settings = settings
        self.environment = environment
        self.history = history
        if #available(iOS 26.0, *) {
            continuedProcessing.onExpire = { [weak self] in
                guard let self, self.currentJob != nil, self.cancelReason == nil else { return }
                // iOS ended the continued-processing task: release the job
                // honestly instead of letting it stall.
                self.cancelReason = .background
                self.jobTask?.cancel()
            }
        }
    }

    // MARK: - Derived state

    var isPaired: Bool { connection.isPaired }

    var isConnected: Bool {
        connection.phase == .connected
    }

    var canAcceptJobs: Bool {
        guard connection.isPaired, connection.client != nil, !manualPause, settings.autoAcceptJobs else { return false }
        guard environment.isNetworkSatisfied else { return false }
        if settings.wifiOnlyTransfer && !environment.isOnWiFi { return false }
        if environment.thermalState == .critical { return false }
        if environment.lowPowerMode { return false }
        if settings.isBatteryLow(battery: environment.batteryLevel, charging: environment.isCharging) { return false }
        if environment.freeDiskBytes > 0 && environment.freeDiskBytes < AppSettings.minimumFreeStorageBytes {
            return false
        }
        return true
    }

    var availabilityLabel: String {
        if !connection.isPaired { return "Not paired" }
        if manualPause || !settings.autoAcceptJobs { return "Paused" }
        if environment.thermalState == .critical {
            return "Thermal hold"
        }
        if settings.isBatteryLow(battery: environment.batteryLevel, charging: environment.isCharging) {
            return "Low battery"
        }
        if settings.wifiOnlyTransfer && !environment.isOnWiFi { return "Waiting for Wi-Fi" }
        if !environment.isNetworkSatisfied { return "No network" }
        if environment.lowPowerMode { return "Low power mode" }
        if environment.thermalState == .serious { return "Thermal throttling" }
        return "Accepting jobs"
    }

    var currentStageLabel: String {
        guard let progress else { return runState.title }
        switch progress.stage {
        case "downloading": return "Receiving input"
        case "loading": return "Loading page"
        case "capturing": return "Capturing"
        case "validating": return "Validating media"
        case "serving": return "Serving site"
        case "viewing": return "Viewing"
        case "encoding": return "Encoding"
        case "verifying": return "Verifying output"
        case "uploading": return "Uploading output"
        case "completed": return "Completed"
        default: return progress.stage.capitalized
        }
    }

    var completedCount: Int { history.completedCount }
    var failedCount: Int { history.failedCount }
    var totalProcessedBytes: Int64 { history.totalProcessedBytes }

    var queuedJobs: [JobSummary] {
        jobs.filter { $0.state == "queued" }.sorted { $0.sortDate > $1.sortDate }
    }

    var activeJobs: [JobSummary] {
        jobs.filter { $0.isActive }
    }

    var terminalJobs: [JobSummary] {
        jobs.filter { $0.isTerminal }
    }

    // MARK: - Lifecycle

    func start() {
        guard !started else { return }
        started = true
        cleanStaleWork()
        settings.onChange = { [weak self] in
            guard let self else { return }
            self.registrationNeeded = true
            Task { @MainActor [weak self] in
                await self?.heartbeatOnce()
                self?.updateRunState()
            }
        }
        heartbeatTask = Task { @MainActor [weak self] in
            await self?.heartbeatLoop()
        }
        pollTask = Task { @MainActor [weak self] in
            await self?.pollLoop()
        }
        listTask = Task { @MainActor [weak self] in
            await self?.listLoop()
        }
        monitorTask = Task { @MainActor [weak self] in
            await self?.monitorLoop()
        }
        updateRunState()
    }

    func stop() {
        started = false
        pollTask?.cancel()
        heartbeatTask?.cancel()
        listTask?.cancel()
        monitorTask?.cancel()
        jobTask?.cancel()
        endBackgroundTask()
        backgroundKeeper.stop()
        backgroundKeepAliveActive = false
        if #available(iOS 26.0, *) {
            continuedProcessing.stop()
        }
        UIApplication.shared.isIdleTimerDisabled = false
    }

    func setManualPause(_ paused: Bool) {
        manualPause = paused
        updateRunState()
        Task { @MainActor [weak self] in await self?.heartbeatOnce() }
    }

    func reconnectNow() {
        guard connection.isPaired else { return }
        registrationNeeded = true
        lastError = nil
        Task { @MainActor [weak self] in await self?.heartbeatOnce() }
    }

    // MARK: - Heartbeat

    private func heartbeatLoop() async {
        while !Task.isCancelled {
            if connection.client == nil || !connection.isPaired {
                runState = .disconnected
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                continue
            }
            await heartbeatOnce()
            let interval = max(3.0, min(15.0, connection.serverInfo?.heartbeatIntervalSeconds ?? 10.0))
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
        }
    }

    private func heartbeatOnce() async {
        guard let client = connection.client, connection.isPaired else {
            runState = .disconnected
            return
        }
        do {
            if registrationNeeded || capabilities == nil {
                try await register(client)
            }
            let request = HeartbeatRequest(
                availability: canAcceptJobs ? "idle" : "paused",
                thermalState: environment.thermalStateCode,
                batteryLevel: environment.batteryLevelForServer,
                isCharging: environment.isCharging,
                lowPowerMode: environment.lowPowerMode,
                currentJobId: currentJob?.id,
                leaseToken: currentJob?.leaseToken,
                capabilities: nil,
                appState: isInBackground ? "background" : "foreground"
            )
            let response = try await client.heartbeat(request)
            lastHeartbeat = Date()
            serverInfo = connection.serverInfo
            if connection.phase != .connected {
                connection.markConnected(server: connection.serverInfo)
            }
            updateRunState()

            let lease = response.lease
            if lease.jobFinished == true, currentJob != nil {
                // The job finished on the server while a response was lost.
                // Let the runner finish its current local step, then refresh.
                lastError = "The PC reports this job already reached '\(lease.state ?? "a final state")'."
            }
            if lease.leaseValid == false, currentJob != nil, cancelReason == nil {
                leaseLost = true
                cancelReason = .leaseLost
                jobTask?.cancel()
            }
            if lease.cancelRequested, currentJob != nil, cancelReason == nil {
                cancelReason = .remoteCancel
                jobTask?.cancel()
            }
        } catch is CancellationError {
            return
        } catch let error as APIError {
            handleConnectionError(error)
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func register(_ client: APIClient) async throws {
        let detected = CapabilitiesService.detect(settings: settings, environment: environment)
        let request = RegisterRequest(
            name: connection.workerName,
            model: CapabilitiesService.deviceModelIdentifier(),
            osVersion: UIDevice.current.systemVersion,
            appVersion: CapabilitiesService.appVersion(),
            protocolVersion: ConnectionManager.protocolVersion,
            capabilities: detected,
            thermalState: environment.thermalStateCode,
            batteryLevel: environment.batteryLevelForServer,
            isCharging: environment.isCharging,
            lowPowerMode: environment.lowPowerMode,
            availability: canAcceptJobs ? "idle" : "paused"
        )
        let response = try await client.register(request)
        capabilities = detected
        serverInfo = response.server
        connection.updateServerInfo(response.server)
        connection.markConnected(server: response.server)
        registrationNeeded = false
    }

    private func handleConnectionError(_ error: APIError) {
        if error.statusCode == 401 || error.statusCode == 403 || error.statusCode == 426 {
            connection.markAuthFailed(error.message)
            registrationNeeded = true
            runState = .disconnected
            lastError = error.message
            return
        }
        if error.isConnectivityFailure || error.statusCode == nil {
            connection.markDisconnected(error.localizedDescription)
            registrationNeeded = true
            runState = .disconnected
        }
        lastError = error.message
    }

    // MARK: - Polling

    private func pollLoop() async {
        while !Task.isCancelled {
            guard connection.client != nil, connection.isPaired, currentJob == nil else {
                updateRunState()
                try? await Task.sleep(nanoseconds: 800_000_000)
                continue
            }
            guard canAcceptJobs else {
                updateRunState()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                continue
            }
            guard let client = connection.client else {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                continue
            }
            do {
                if registrationNeeded || capabilities == nil {
                    try await register(client)
                }
                let job = try await client.nextJob(waitSeconds: 8)
                pollBackoff = 1
                if let job {
                    await execute(job)
                } else {
                    updateRunState()
                }
            } catch is CancellationError {
                break
            } catch let error as APIError {
                if error.statusCode == 401 || error.statusCode == 403 || error.statusCode == 426 {
                    handleConnectionError(error)
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                } else if error.statusCode == 409 {
                    if error.code == "WORKER_BUSY" {
                        await refreshJobs()
                    }
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                } else if error.isLeaseLost {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                } else {
                    handleConnectionError(error)
                    let delay = pollBackoff
                    pollBackoff = min(30, pollBackoff * 2)
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
            } catch {
                lastError = error.localizedDescription
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
            updateRunState()
        }
    }

    private func listLoop() async {
        while !Task.isCancelled {
            if connection.isPaired, connection.client != nil {
                await refreshJobs()
            }
            try? await Task.sleep(nanoseconds: 4_000_000_000)
        }
    }

    func refreshJobs() async {
        guard let client = connection.client, connection.isPaired else {
            jobs = []
            return
        }
        do {
            let latest = try await client.listJobs(limit: 100)
            jobs = latest
            history.merge(serverJobs: latest)
        } catch is CancellationError {
            return
        } catch let error as APIError {
            if error.statusCode == 401 || error.statusCode == 403 {
                connection.markAuthFailed(error.message)
            }
        } catch {
            // Keep the last known list; the heartbeat will surface connection loss.
        }
    }

    // MARK: - Execute one job

    private func execute(_ job: LeaseJob) async {
        guard currentJob == nil else { return }
        guard let client = connection.client, let caps = capabilities else {
            lastError = "Worker capabilities are not ready; releasing the lease."
            try? await connection.client?.release(jobId: job.id, leaseToken: job.leaseToken, reason: "capabilities_not_ready")
            return
        }
        currentJob = job
        cancelReason = nil
        leaseLost = false
        let initialStage = (job.jobType == "web_shot" || job.jobType == "view") ? "loading" : "downloading"
        progress = JobProgressSnapshot(
            stage: initialStage,
            stageProgress: 0,
            overall: 0,
            encodedSeconds: nil,
            totalSeconds: nil,
            speed: nil,
            etaSeconds: nil,
            uploadedBytes: nil,
            outputBytes: nil,
            servedUrl: nil
        )
        updateRunState()
        beginForegroundWork()
        updateBackgroundWork()
        if #available(iOS 26.0, *), !isInBackground {
            // iOS accepts continued-processing requests only from the
            // foreground. A job claimed while already backgrounded keeps the
            // silent audio fallback.
            continuedProcessing.jobStarted(job, progress: progress)
        }

        let runner = JobRunner(
            job: job,
            leaseToken: job.leaseToken,
            api: client,
            settings: settings,
            environment: environment,
            capabilities: caps
        )
        currentRunner = runner
        runner.onViewerSession = { [weak self] session in
            self?.viewerSession = session
        }
        runner.onProgress = { [weak self] snapshot in
            guard let self else { return }
            self.progress = snapshot
            if #available(iOS 26.0, *) {
                self.continuedProcessing.update(progress: snapshot)
            }
            self.updateRunState()
        }
        runner.onRemoteCancel = { [weak self] in
            guard let self, self.cancelReason == nil else { return }
            self.cancelReason = .remoteCancel
            self.jobTask?.cancel()
        }
        runner.onLeaseLost = { [weak self] in
            guard let self, self.cancelReason == nil else { return }
            self.leaseLost = true
            self.cancelReason = .leaseLost
            self.jobTask?.cancel()
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let result = try await runner.run()
                self.history.record(
                    from: job,
                    state: "completed",
                    outputBytes: result.verified.fileSize,
                    durationSeconds: result.verified.durationSeconds,
                    speed: result.encodingSpeed
                )
                self.lastError = nil
                self.lastJobFinishedAt = Date()
            } catch is CancellationError {
                await self.finishAborted(job: job, client: client)
            } catch let failure as JobFailure {
                await self.failJob(job: job, failure: failure, client: client)
            } catch let error as APIError {
                await self.failJob(
                    job: job,
                    failure: JobFailure(code: "TRANSPORT_ERROR", message: error.localizedDescription, retryable: true),
                    client: client
                )
            } catch {
                await self.failJob(
                    job: job,
                    failure: JobFailure(code: "INTERNAL_ERROR", message: error.localizedDescription, retryable: true),
                    client: client
                )
            }
            self.finishCurrentJob()
        }
        jobTask = task
        await task.value
        endForegroundWork()
    }

    private func finishAborted(job: LeaseJob, client: APIClient) async {
        let reason = cancelReason ?? .userCancel
        switch reason {
        case .leaseLost:
            history.record(
                from: job,
                state: "interrupted",
                outputBytes: 0,
                durationSeconds: 0,
                speed: nil,
                error: JobFailure.leaseLost()
            )
            lastError = "Lease lost: the PC reassigned this job. Local work was discarded."
        case .remoteCancel:
            _ = try? await client.fail(
                jobId: job.id,
                leaseToken: job.leaseToken,
                body: FailRequest(code: "CANCELED", message: "Canceled from the PC.", retryable: false)
            )
            history.record(from: job, state: "canceled", outputBytes: 0, durationSeconds: 0, speed: nil)
            lastError = nil
        case .userCancel:
            _ = try? await client.fail(
                jobId: job.id,
                leaseToken: job.leaseToken,
                body: FailRequest(code: "CANCELED", message: "Canceled on the iPhone.", retryable: false)
            )
            history.record(from: job, state: "canceled", outputBytes: 0, durationSeconds: 0, speed: nil)
            lastError = nil
        case .thermal:
            _ = try? await client.release(jobId: job.id, leaseToken: job.leaseToken, reason: "thermal_throttled")
            history.record(
                from: job,
                state: "interrupted",
                outputBytes: 0,
                durationSeconds: 0,
                speed: nil,
                error: JobFailure(code: "THERMAL_PAUSED", message: "Paused because the iPhone reached a critical thermal state.", retryable: true)
            )
            lastError = "Thermal hold: the job was released back to the PC."
        case .lowPower:
            _ = try? await client.release(jobId: job.id, leaseToken: job.leaseToken, reason: "low_battery")
            history.record(
                from: job,
                state: "interrupted",
                outputBytes: 0,
                durationSeconds: 0,
                speed: nil,
                error: JobFailure(code: "LOW_BATTERY", message: "Paused because the battery is low and the phone is unplugged.", retryable: true)
            )
            lastError = "Low battery: connect power or lower the battery threshold."
        case .background:
            _ = try? await client.release(jobId: job.id, leaseToken: job.leaseToken, reason: "app_backgrounded")
            history.record(
                from: job,
                state: "interrupted",
                outputBytes: 0,
                durationSeconds: 0,
                speed: nil,
                error: JobFailure(code: "APP_SUSPENDED", message: "The app moved to the background; the job was released for another attempt.", retryable: true)
            )
            lastError = "The job was released because iOS backgrounded the app."
        }
        await refreshJobs()
    }

    private func failJob(job: LeaseJob, failure: JobFailure, client: APIClient) async {
        if leaseLost || failure.code == "LEASE_LOST" {
            history.record(
                from: job,
                state: "interrupted",
                outputBytes: 0,
                durationSeconds: 0,
                speed: nil,
                error: JobFailure.leaseLost()
            )
            return
        }
        do {
            let summary = try await client.fail(
                jobId: job.id,
                leaseToken: job.leaseToken,
                body: FailRequest(code: failure.code, message: failure.message, retryable: failure.retryable)
            )
            let recordState: String
            switch summary?.state {
            case "queued": recordState = "interrupted"
            case "canceled": recordState = "canceled"
            case "completed": recordState = "completed"
            default: recordState = "failed"
            }
            history.record(
                from: job,
                state: recordState,
                outputBytes: 0,
                durationSeconds: 0,
                speed: nil,
                error: failure
            )
            lastError = "\(failure.code): \(failure.message)"
        } catch let error as APIError where error.isLeaseLost {
            history.record(
                from: job,
                state: "interrupted",
                outputBytes: 0,
                durationSeconds: 0,
                speed: nil,
                error: JobFailure.leaseLost()
            )
            lastError = "Lease lost before the failure could be reported."
        } catch {
            history.record(
                from: job,
                state: "interrupted",
                outputBytes: 0,
                durationSeconds: 0,
                speed: nil,
                error: failure
            )
            lastError = "\(failure.code): \(failure.message)"
        }
        await refreshJobs()
    }

    private func finishCurrentJob() {
        var finishedState = "failed"
        if let job = currentJob, let record = history.records.first(where: { $0.jobId == job.id }) {
            finishedState = record.state
            lastFinishSignal = JobFinishSignal(jobId: record.jobId, state: record.state, at: Date())
        }
        currentJob = nil
        currentRunner = nil
        jobTask = nil
        progress = nil
        viewerSession?.finish()
        viewerSession = nil
        cancelReason = nil
        leaseLost = false
        lastJobFinishedAt = Date()
        endBackgroundTaskIfJobDone()
        updateRunState()
        if #available(iOS 26.0, *) {
            continuedProcessing.jobFinished(state: finishedState)
        }
        updateBackgroundWork()
        Task { @MainActor [weak self] in await self?.refreshJobs() }
    }

    // MARK: - Controls

    func cancelCurrentJob() {
        guard let job = currentJob, cancelReason == nil else { return }
        cancelReason = .userCancel
        let client = connection.client
        jobTask?.cancel()
        viewerSession?.finish()
        if let client {
            Task { @MainActor in
                _ = try? await client.cancelJob(jobId: job.id)
            }
        }
    }

    func cancelJob(jobId: String) async {
        if currentJob?.id == jobId {
            cancelCurrentJob()
            return
        }
        guard let client = connection.client else { return }
        do {
            _ = try await client.cancelJob(jobId: jobId)
            await refreshJobs()
        } catch let error as APIError {
            lastError = error.message
        } catch {
            lastError = error.localizedDescription
        }
    }

    func retryJob(jobId: String) async {
        guard let client = connection.client else { return }
        do {
            _ = try await client.retryJob(jobId: jobId)
            await refreshJobs()
            lastError = nil
        } catch let error as APIError {
            lastError = error.message
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: - Environment / app lifecycle

    private func monitorLoop() async {
        while !Task.isCancelled {
            updateRunState()
            if currentJob != nil, cancelReason == nil {
                if environment.thermalState == .critical {
                    cancelReason = .thermal
                    jobTask?.cancel()
                } else if settings.isBatteryLow(
                    battery: environment.batteryLevel,
                    charging: environment.isCharging
                ) {
                    cancelReason = .lowPower
                    jobTask?.cancel()
                }
            }
            UIApplication.shared.isIdleTimerDisabled = settings.keepScreenAwake && currentJob != nil
            updateBackgroundWork()
            backgroundKeeper.ensureRunning()
            let keepAliveActive = backgroundKeeper.isActive
            if backgroundKeepAliveActive != keepAliveActive {
                backgroundKeepAliveActive = keepAliveActive
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    private func updateRunState() {
        acceptingJobs = canAcceptJobs
        guard connection.isPaired, connection.client != nil else {
            runState = .disconnected
            return
        }
        if currentJob != nil {
            switch progress?.stage {
            case "downloading": runState = .receiving
            case "uploading": runState = .uploading
            default: runState = .processing
            }
            return
        }
        if environment.thermalState == .serious || environment.thermalState == .critical {
            runState = .thermalThrottling
        } else if !canAcceptJobs {
            runState = .paused
        } else {
            runState = .idle
        }
    }

    func appDidEnterBackground() {
        isInBackground = true
        updateBackgroundWork()
        guard currentJob != nil else { return }
        // Fallback only: the silent audio loop normally keeps the app running,
        // and the expiration handler then leaves the job alone.
        beginBackgroundTask()
    }

    func appWillEnterForeground() {
        isInBackground = false
        updateBackgroundWork()
        endBackgroundTask()
    }

    /// Keeps this iPhone running in the background while a job is being
    /// encoded or while the worker is ready to accept the next one.
    private func updateBackgroundWork() {
        var stayAwake = isInBackground
            && settings.backgroundKeepAlive
            && (currentJob != nil || canAcceptJobs)
        if #available(iOS 26.0, *), continuedProcessing.isRunning {
            // The system continued-processing task already keeps the app awake.
            stayAwake = false
        }
        if stayAwake {
            backgroundKeeper.start()
        } else {
            backgroundKeeper.stop()
        }
        let keepAliveActive = backgroundKeeper.isActive
        if backgroundKeepAliveActive != keepAliveActive {
            backgroundKeepAliveActive = keepAliveActive
        }
    }

    private func beginForegroundWork() {
        UIApplication.shared.isIdleTimerDisabled = settings.keepScreenAwake
    }

    /// A previous process may have been suspended or killed mid-job. The server
    /// has already requeued or failed that lease, so local partial files are
    /// stale and would otherwise accumulate.
    private func cleanStaleWork() {
        let fm = FileManager.default
        let root = EnvironmentMonitor.workDirectory
        guard let children = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else {
            return
        }
        for child in children {
            try? fm.removeItem(at: child)
        }
    }

    private func endForegroundWork() {
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "RenderNodeActiveJob") { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.currentJob != nil, self.cancelReason == nil, !self.backgroundKeeper.isActive {
                    self.cancelReason = .background
                    self.jobTask?.cancel()
                }
                self.endBackgroundTask()
            }
        }
    }

    private func endBackgroundTaskIfJobDone() {
        if currentJob == nil {
            endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}
