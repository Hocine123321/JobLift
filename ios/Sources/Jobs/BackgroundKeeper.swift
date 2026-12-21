import AVFoundation
import UIKit

/// Keeps JobLift running while the app is in the background.
///
/// iOS has no background mode for video encoding and suspends an app shortly
/// after it leaves the foreground. The worker therefore holds an audio
/// background session open with a silent, looping PCM stream — the one
/// background mode a sideloaded app can use without special entitlements.
/// iOS can still stop the app under memory pressure; the worker keeps
/// reporting whatever really happened.
@MainActor
final class BackgroundKeeper {
    private var player: AVAudioPlayer?
    private var wantsToRun = false
    private var observers: [NSObjectProtocol] = []
    private var resumeTask: Task<Void, Never>?

    /// True while the silent loop is keeping the app alive in the background.
    var isActive: Bool {
        wantsToRun && player?.isPlaying == true
    }

    init() {
        let center = NotificationCenter.default
        observers.append(
            center.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                Task { @MainActor [weak self] in self?.handleInterruption(notification) }
            }
        )
        observers.append(
            center.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.ensureRunning() }
            }
        )
        observers.append(
            center.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.ensureRunning() }
            }
        )
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    func start() {
        wantsToRun = true
        guard !isActive else { return }
        resume()
    }

    func stop() {
        wantsToRun = false
        resumeTask?.cancel()
        resumeTask = nil
        player?.stop()
        player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Called from the worker's monitor tick: restarts the loop if iOS paused
    /// or interrupted it while the app should still be running.
    func ensureRunning() {
        guard wantsToRun, !isActive else { return }
        resume()
    }

    private func resume() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            if player == nil {
                let player = try AVAudioPlayer(data: Self.silentWave)
                player.numberOfLoops = -1
                player.prepareToPlay()
                self.player = player
            }
            guard player?.play() == true else {
                throw NSError(
                    domain: "JobLift.BackgroundKeeper",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "The silent audio loop did not start."]
                )
            }
        } catch {
            player?.stop()
            player = nil
        }
    }

    private func handleInterruption(_ notification: Notification) {
        guard wantsToRun else { return }
        let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
        if rawType == AVAudioSession.InterruptionType.began.rawValue {
            scheduleResumeAttempts()
        } else if rawType == AVAudioSession.InterruptionType.ended.rawValue {
            resumeTask?.cancel()
            resumeTask = nil
            resume()
        }
    }

    /// Some interruptions end without an `.ended` notification reaching the
    /// app; retry a few times so the silent loop comes back and the worker
    /// stays online.
    private func scheduleResumeAttempts() {
        resumeTask?.cancel()
        resumeTask = Task { @MainActor [weak self] in
            for delay in [1.0, 3.0, 8.0, 15.0] {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled, let self, self.wantsToRun else { return }
                if self.isActive { return }
                self.resume()
            }
        }
    }

    /// One second of 16-bit mono silence at 8 kHz, wrapped in a WAV header.
    /// Internal so a test can verify the loop the player is given.
    static let silentWave: Data = {
        let sampleRate: UInt32 = 8_000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample) / 8
        let dataSize = UInt32(sampleRate)
        var data = Data()
        data.append(contentsOf: Array("RIFF".utf8))
        data.appendLittleEndian(36 + dataSize)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        data.appendLittleEndian(UInt32(16))
        data.appendLittleEndian(UInt16(1))
        data.appendLittleEndian(channels)
        data.appendLittleEndian(sampleRate)
        data.appendLittleEndian(byteRate)
        data.appendLittleEndian(channels * bitsPerSample / 8)
        data.appendLittleEndian(bitsPerSample)
        data.append(contentsOf: Array("data".utf8))
        data.appendLittleEndian(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }()
}

private extension Data {
    mutating func appendLittleEndian(_ value: UInt16) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }

    mutating func appendLittleEndian(_ value: UInt32) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }
}
