import Foundation
import AVFoundation
import VideoToolbox
import CoreMedia
import CoreVideo
import CoreGraphics
import AudioToolbox

struct EncodingProgressUpdate: Equatable {
    let mediaSeconds: Double
    let totalSeconds: Double
    let speed: Double
    let etaSeconds: Double?
    let elapsedSeconds: Double
}

struct EncodingOutcome: Equatable {
    let outputURL: URL
    let width: Int
    let height: Int
    let bitrateKbps: Int?
    let durationSeconds: Double
    let hasAudio: Bool
    let videoCodec: String
    let hardwareSpecRequested: Bool
}

enum AudioPlan: Equatable {
    case none
    case passthrough
    case aac(bitrateKbps: Int, channels: Int, sampleRate: Double)
}

/// Everything derived from the job plus the probed input media. Built before
/// acknowledgement so an invalid or unsupported job is rejected honestly.
struct EncodingPlan {
    let job: LeaseJob
    let inputURL: URL
    let outputURL: URL
    let asset: AVURLAsset
    let videoTrack: AVAssetTrack
    let audioTrack: AVAssetTrack?
    let videoSourceFormat: CMFormatDescription?
    let audioSourceFormat: CMFormatDescription?
    let duration: CMTime
    let durationSeconds: Double
    let naturalSize: CGSize
    let preferredTransform: CGAffineTransform
    let target: TargetGeometry
    let effectiveFPS: Double
    let bitrateKbps: Int
    let outputCodec: String            // h264, hevc, or copy
    let sourceVideoCodec: String?
    let audioPlan: AudioPlan
    let hardwareMode: HardwareEncodingMode
    let maximumLongEdge: Int?
    let maximumShortEdge: Int?

    var isPassthrough: Bool { outputCodec == "copy" }
    var expectsAudio: Bool { audioPlan != .none }
}

enum EncodingPipeline {
    // MARK: - Inspection / planning

    /// Validate the input media and produce a concrete encoding plan. Called
    /// before the job is acknowledged, and again used by the encoder.
    @MainActor
    static func prepare(
        job: LeaseJob,
        inputURL: URL,
        outputURL: URL,
        settings: AppSettings,
        capabilities: WorkerCapabilities
    ) async throws -> EncodingPlan {
        try JobValidation.validate(job: job, settings: settings, capabilities: capabilities)

        let asset = AVURLAsset(
            url: inputURL,
            options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]
        )
        let duration: CMTime
        let playable: Bool
        let videoTracks: [AVAssetTrack]
        let audioTracks: [AVAssetTrack]
        do {
            duration = try await asset.load(.duration)
            playable = try await asset.load(.isPlayable)
            videoTracks = try await asset.loadTracks(withMediaType: .video)
            audioTracks = try await asset.loadTracks(withMediaType: .audio)
        } catch {
            throw JobFailure(
                code: "INVALID_INPUT",
                message: "AVFoundation could not read the input: \(error.localizedDescription)",
                retryable: false
            )
        }
        guard playable else {
            throw JobFailure(code: "INVALID_INPUT", message: "The input file is not playable.", retryable: false)
        }
        guard duration.isValid, duration.isNumeric, duration.seconds.isFinite, duration.seconds > 0 else {
            throw JobFailure(code: "INVALID_INPUT", message: "The input has no usable duration.", retryable: false)
        }
        guard let videoTrack = videoTracks.first else {
            throw JobFailure(code: "INVALID_INPUT", message: "The input has no video track.", retryable: false)
        }

        let naturalSize: CGSize
        let preferredTransform: CGAffineTransform
        let nominalFrameRate: Float
        let videoFormats: [CMFormatDescription]
        do {
            naturalSize = try await videoTrack.load(.naturalSize)
            preferredTransform = try await videoTrack.load(.preferredTransform)
            nominalFrameRate = try await videoTrack.load(.nominalFrameRate)
            videoFormats = try await videoTrack.load(.formatDescriptions)
        } catch {
            throw JobFailure(
                code: "INVALID_INPUT",
                message: "Could not read the input video track: \(error.localizedDescription)",
                retryable: false
            )
        }

        let sourceSubtype = videoFormats.first.map { CMFormatDescriptionGetMediaSubType($0) }
        let sourceVideoCodec = sourceSubtype.flatMap { OutputVerifier.codecName(for: $0) }
        let outputCodec = job.codec.lowercased()

        if let format = videoFormats.first, Self.isHDR(format), outputCodec != "copy" {
            throw JobFailure(
                code: "HDR_TONE_MAPPING_UNSUPPORTED",
                message: "This input is HDR. JobLift does not tone-map HDR to SDR; submit a codec 'copy' remux to keep HDR, or convert it on the PC.",
                retryable: false
            )
        }
        if audioTracks.count > 1, job.audio.mode != .none {
            throw JobFailure(
                code: "MULTIPLE_AUDIO_TRACKS_UNSUPPORTED",
                message: "The input has \(audioTracks.count) audio tracks. This version processes a single track; submit audio mode 'none' or a single-track source.",
                retryable: false
            )
        }

        if outputCodec == "copy" && sourceVideoCodec == nil {
            throw JobFailure(
                code: "UNSUPPORTED_MUX_SOURCE",
                message: "Remuxing supports H.264 or HEVC video sources only.",
                retryable: false
            )
        }

        let target = try JobValidation.targetGeometry(
            resolution: job.resolution,
            naturalSize: naturalSize,
            preferredTransform: preferredTransform,
            allowUpscale: job.allowUpscale
        )

        if let edges = settings.maxResolution.edges {
            let actualLong = max(target.width, target.height)
            let actualShort = min(target.width, target.height)
            if actualLong > edges.long || actualShort > edges.short {
                throw JobFailure(
                    code: "RESOLUTION_LIMIT",
                    message: "The resulting \(actualLong)x\(actualShort) output exceeds this phone's \(settings.maxResolution.label) limit.",
                    retryable: false
                )
            }
        }

        let sourceFPS = nominalFrameRate.isFinite && nominalFrameRate > 0 ? Double(nominalFrameRate) : 30.0
        let effectiveFPS = min(120, max(1, job.targetFPS ?? sourceFPS))
        let thermalScale = settings.adaptiveBitrateScale(
            thermal: ProcessInfo.processInfo.thermalState,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled
        )
        let bitrate = outputCodec == "copy"
            ? 0
            : BitrateCalculator.bitrateKbps(
                job: job,
                width: target.width,
                height: target.height,
                fps: effectiveFPS,
                thermalScale: thermalScale
            )

        let audioTrack = audioTracks.first
        var audioFormat: CMFormatDescription?
        if let audioTrack {
            audioFormat = try? await audioTrack.load(.formatDescriptions).first
        }
        if let audioFormat {
            if job.audio.mode == .copy, !Self.isAACCompatible(audioFormat) {
                throw JobFailure(
                    code: "AUDIO_COPY_UNSUPPORTED",
                    message: "The source audio codec cannot be copied into an MP4. Request audio mode 'aac' to re-encode it.",
                    retryable: false
                )
            }
            if job.audio.mode == .aac, Self.audioFormatInfo(audioFormat).channels > 2 {
                throw JobFailure(
                    code: "MULTICHANNEL_AUDIO_UNSUPPORTED",
                    message: "This version encodes mono or stereo AAC only. Request audio mode 'copy' for a compatible source, or 'none'.",
                    retryable: false
                )
            }
        }
        let audioPlan = Self.planAudio(
            job: job,
            audioTrack: audioTrack,
            audioFormat: audioFormat
        )

        return EncodingPlan(
            job: job,
            inputURL: inputURL,
            outputURL: outputURL,
            asset: asset,
            videoTrack: videoTrack,
            audioTrack: audioTrack,
            videoSourceFormat: videoFormats.first,
            audioSourceFormat: audioFormat,
            duration: duration,
            durationSeconds: duration.seconds,
            naturalSize: naturalSize,
            preferredTransform: preferredTransform,
            target: target,
            effectiveFPS: effectiveFPS,
            bitrateKbps: bitrate,
            outputCodec: outputCodec,
            sourceVideoCodec: sourceVideoCodec,
            audioPlan: audioPlan,
            hardwareMode: settings.hardwareEncodingMode,
            maximumLongEdge: settings.maxLongEdge,
            maximumShortEdge: settings.maxShortEdge
        )
    }

    private static func planAudio(
        job: LeaseJob,
        audioTrack: AVAssetTrack?,
        audioFormat: CMFormatDescription?
    ) -> AudioPlan {
        guard let audioTrack, let audioFormat else { return .none }
        _ = audioTrack
        switch job.audio.mode {
        case .none:
            return .none
        case .copy:
            if Self.isAACCompatible(audioFormat) {
                return .passthrough
            }
            // Stream copy is only possible when the source audio already fits an
            // MP4. Rather than silently dropping audio, re-encode it to AAC.
            let info = Self.audioFormatInfo(audioFormat)
            return .aac(
                bitrateKbps: job.audio.bitrateKbps ?? 192,
                channels: min(2, max(1, info.channels)),
                sampleRate: info.sampleRate
            )
        case .aac:
            let info = Self.audioFormatInfo(audioFormat)
            let channels = job.audio.channels ?? min(2, max(1, info.channels))
            return .aac(
                bitrateKbps: job.audio.bitrateKbps ?? 192,
                channels: min(2, max(1, channels)),
                sampleRate: info.sampleRate
            )
        }
    }

    /// Detect HDR transfer functions/wide-gamut primaries before an SDR encode.
    static func isHDR(_ format: CMFormatDescription) -> Bool {
        guard let extensions = CMFormatDescriptionGetExtensions(format) as NSDictionary? else {
            return false
        }
        if let transfer = extensions[kCMFormatDescriptionExtension_TransferFunction as String] as? String {
            if transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String) ||
                transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String) {
                return true
            }
        }
        if let primaries = extensions[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String,
           primaries == (kCMFormatDescriptionColorPrimaries_ITU_R_2020 as String) {
            return true
        }
        return false
    }

    static func isAACCompatible(_ format: CMFormatDescription) -> Bool {
        let subtype = CMFormatDescriptionGetMediaSubType(format)
        switch subtype {
        case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2,
             kAudioFormatMPEG4AAC_LD, kAudioFormatMPEG4AAC_ELD:
            return true
        default:
            return false
        }
    }

    static func audioFormatInfo(_ format: CMFormatDescription) -> (sampleRate: Double, channels: Int) {
        guard let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else {
            return (48000, 2)
        }
        let rate = asbd.mSampleRate
        let sampleRate = (rate.isFinite && rate >= 8000 && rate <= 96000) ? rate : 48000
        let channels = Int(asbd.mChannelsPerFrame)
        return (sampleRate, max(1, channels > 0 ? channels : 2))
    }

    // MARK: - Encode

    static func encode(
        plan: EncodingPlan,
        progress: @escaping (EncodingProgressUpdate) -> Void
    ) async throws -> EncodingOutcome {
        try Task.checkCancellation()
        try? FileManager.default.removeItem(at: plan.outputURL)
        try FileManager.default.createDirectory(
            at: plan.outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let coordinator = EncodingCoordinator(plan: plan, progress: progress)
        return try await withTaskCancellationHandler {
            try await coordinator.run()
        } onCancel: {
            coordinator.cancel()
        }
    }
}

// MARK: - Coordinator

/// Owns AVAssetReader, AVAssetWriter and their pull pumps on one serial queue.
/// Sample buffers are appended one at a time, so memory use does not grow with
/// file length. The continuation is resumed exactly once on success, failure
/// or cancellation.
private final class EncodingCoordinator: @unchecked Sendable {
    fileprivate enum PumpKind { case video, audio }

    private final class TrackPump {
        let kind: PumpKind
        let output: AVAssetReaderOutput
        let input: AVAssetWriterInput
        weak var coordinator: EncodingCoordinator?
        private var finished = false
        private var started = false
        private let queue: DispatchQueue

        init(kind: PumpKind, output: AVAssetReaderOutput, input: AVAssetWriterInput, queue: DispatchQueue, coordinator: EncodingCoordinator) {
            self.kind = kind
            self.output = output
            self.input = input
            self.queue = queue
            self.coordinator = coordinator
        }

        func start() {
            guard !started else { return }
            started = true
            input.requestMediaDataWhenReady(on: queue) { [weak self] in
                self?.pump()
            }
        }

        func stopRequesting() {
            finished = true
        }

        private func pump() {
            guard !finished, let coordinator, !coordinator.isCancelled else { return }
            while input.isReadyForMoreMediaData {
                if coordinator.isCancelled { return }
                guard let sample = output.copyNextSampleBuffer() else {
                    finished = true
                    input.markAsFinished()
                    coordinator.pumpFinished(kind)
                    return
                }
                let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                if !input.append(sample) {
                    finished = true
                    coordinator.pumpFailed(kind)
                    return
                }
                coordinator.sampleAppended(kind: kind, pts: pts)
            }
        }
    }

    private let plan: EncodingPlan
    private let progress: (EncodingProgressUpdate) -> Void
    private let queue = DispatchQueue(label: "app.rendernode.encoding", qos: .userInitiated)

    private let lock = NSLock()
    private var continuation: CheckedContinuation<EncodingOutcome, Error>?
    private var resolved = false
    private var cancelFlag = false

    // All properties below are touched only on `queue` unless noted.
    private var reader: AVAssetReader?
    private var writer: AVAssetWriter?
    private var pumps: [TrackPump] = []
    private var pendingPumps = 0
    private var finishing = false
    private var startWall: CFTimeInterval = 0
    private var lastReportedMedia: Double = 0
    private var lastReportedWall: CFTimeInterval = 0
    private var highestMediaSeconds: Double = 0
    private var requestedHardware = false

    init(plan: EncodingPlan, progress: @escaping (EncodingProgressUpdate) -> Void) {
        self.plan = plan
        self.progress = progress
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelFlag
    }

    func run() async throws -> EncodingOutcome {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<EncodingOutcome, Error>) in
            lock.lock()
            self.continuation = continuation
            if cancelFlag {
                let cont = self.continuation
                self.continuation = nil
                self.resolved = true
                lock.unlock()
                cont?.resume(throwing: CancellationError())
                return
            }
            lock.unlock()
            queue.async { [weak self] in self?.start() }
        }
    }

    func cancel() {
        lock.lock()
        let shouldSignal = !cancelFlag
        cancelFlag = true
        lock.unlock()
        guard shouldSignal else { return }
        queue.async { [weak self] in self?.handleCancellation() }
    }

    private func handleCancellation() {
        guard !resolvedOnQueue else { return }
        resolvedOnQueue = true
        pumps.forEach { $0.stopRequesting() }
        reader?.cancelReading()
        if let writer, writer.status == .writing {
            writer.cancelWriting()
        }
        try? FileManager.default.removeItem(at: plan.outputURL)
        resolve(.failure(CancellationError()))
    }

    private var resolvedOnQueue = false

    private func resolve(_ result: Result<EncodingOutcome, Error>) {
        lock.lock()
        if resolved {
            lock.unlock()
            return
        }
        resolved = true
        resolvedOnQueue = true
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(with: result)
    }

    // MARK: Setup + pumps (all on queue)

    private func start() {
        if isCancelled {
            handleCancellation()
            return
        }
        do {
            try configure()
            startWall = CACurrentMediaTime()
            lastReportedWall = startWall
            guard let writer, let reader else {
                throw JobFailure(code: "ENCODER_SETUP_FAILED", message: "Encoder was not configured.", retryable: false)
            }
            guard writer.startWriting() else {
                throw JobFailure(
                    code: "ENCODER_START_FAILED",
                    message: writer.error?.localizedDescription ?? "AVAssetWriter could not start.",
                    retryable: false
                )
            }
            writer.startSession(atSourceTime: .zero)
            guard reader.startReading() else {
                if writer.status == .writing { writer.cancelWriting() }
                throw JobFailure(
                    code: "DECODER_START_FAILED",
                    message: reader.error?.localizedDescription ?? "AVAssetReader could not start.",
                    retryable: false
                )
            }
            pendingPumps = pumps.count
            guard pendingPumps > 0 else {
                throw JobFailure(code: "ENCODER_SETUP_FAILED", message: "No media tracks were configured.", retryable: false)
            }
            pumps.forEach { $0.start() }
        } catch {
            cleanupAfterFailure()
            resolve(.failure(error))
        }
    }

    private func cleanupAfterFailure() {
        pumps.forEach { $0.stopRequesting() }
        reader?.cancelReading()
        if let writer, writer.status == .writing { writer.cancelWriting() }
    }

    private func configure() throws {
        let reader = try AVAssetReader(asset: plan.asset)
        let writer = try AVAssetWriter(outputURL: plan.outputURL, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        reader.timeRange = CMTimeRange(start: .zero, duration: plan.duration)
        self.reader = reader
        self.writer = writer

        var pumpList: [TrackPump] = []

        // Video
        let videoWriterInput: AVAssetWriterInput
        let videoReaderOutput: AVAssetReaderOutput

        if plan.isPassthrough {
            let input = AVAssetWriterInput(
                mediaType: .video,
                outputSettings: nil,
                sourceFormatHint: plan.videoSourceFormat
            )
            input.expectsMediaDataInRealTime = false
            input.transform = plan.preferredTransform
            guard writer.canAdd(input) else {
                throw JobFailure(code: "MUX_SETUP_FAILED", message: "AVAssetWriter rejected the video passthrough input.", retryable: false)
            }
            writer.add(input)
            let output = AVAssetReaderTrackOutput(track: plan.videoTrack, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else {
                throw JobFailure(code: "MUX_SETUP_FAILED", message: "AVAssetReader rejected the video passthrough output.", retryable: false)
            }
            reader.add(output)
            videoWriterInput = input
            videoReaderOutput = output
        } else {
            let videoOutput = AVAssetReaderVideoCompositionOutput(
                videoTracks: [plan.videoTrack],
                videoSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
                ]
            )
            videoOutput.videoComposition = makeVideoComposition()
            videoOutput.alwaysCopiesSampleData = false
            guard reader.canAdd(videoOutput) else {
                throw JobFailure(code: "DECODER_SETUP_FAILED", message: "AVAssetReader rejected the video composition output.", retryable: false)
            }
            reader.add(videoOutput)

            let settings = try makeVideoOutputSettings(writer: writer)
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else {
                throw JobFailure(code: "ENCODER_SETTINGS_UNSUPPORTED", message: "AVAssetWriter rejected the requested video settings.", retryable: false)
            }
            writer.add(input)
            videoWriterInput = input
            videoReaderOutput = videoOutput
        }

        pumpList.append(
            TrackPump(kind: .video, output: videoReaderOutput, input: videoWriterInput, queue: queue, coordinator: self)
        )

        // Audio
        if let audioTrack = plan.audioTrack {
            switch plan.audioPlan {
            case .none:
                break
            case .passthrough:
                let settings = plan.audioSourceFormat
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: settings)
                input.expectsMediaDataInRealTime = false
                guard writer.canAdd(input) else {
                    throw JobFailure(code: "MUX_SETUP_FAILED", message: "AVAssetWriter rejected the audio passthrough input.", retryable: false)
                }
                writer.add(input)
                let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
                output.alwaysCopiesSampleData = false
                guard reader.canAdd(output) else {
                    throw JobFailure(code: "MUX_SETUP_FAILED", message: "AVAssetReader rejected the audio passthrough output.", retryable: false)
                }
                reader.add(output)
                pumpList.append(
                    TrackPump(kind: .audio, output: output, input: input, queue: queue, coordinator: self)
                )
            case .aac(let bitrateKbps, let channels, let sampleRate):
                let audioSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: sampleRate,
                    AVNumberOfChannelsKey: channels,
                    AVEncoderBitRateKey: bitrateKbps * 1000,
                ]
                guard writer.canApply(outputSettings: audioSettings, forMediaType: .audio) else {
                    throw JobFailure(code: "AUDIO_SETTINGS_UNSUPPORTED", message: "AVAssetWriter rejected the AAC settings.", retryable: false)
                }
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
                input.expectsMediaDataInRealTime = false
                guard writer.canAdd(input) else {
                    throw JobFailure(code: "AUDIO_SETUP_FAILED", message: "AVAssetWriter rejected the audio input.", retryable: false)
                }
                writer.add(input)
                let readerSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: sampleRate,
                    AVNumberOfChannelsKey: channels,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false,
                ]
                let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: readerSettings)
                output.alwaysCopiesSampleData = false
                guard reader.canAdd(output) else {
                    throw JobFailure(code: "AUDIO_SETUP_FAILED", message: "AVAssetReader rejected the audio output.", retryable: false)
                }
                reader.add(output)
                pumpList.append(
                    TrackPump(kind: .audio, output: output, input: input, queue: queue, coordinator: self)
                )
            }
        }

        pumps = pumpList
    }

    private func makeVideoComposition() -> AVMutableVideoComposition {
        let transformedRect = CGRect(origin: .zero, size: plan.naturalSize).applying(plan.preferredTransform)
        let normalized = plan.preferredTransform.concatenating(
            CGAffineTransform(translationX: -transformedRect.minX, y: -transformedRect.minY)
        )
        let finalTransform = normalized
            .concatenating(CGAffineTransform(scaleX: plan.target.scale, y: plan.target.scale))
            .concatenating(CGAffineTransform(translationX: plan.target.offsetX, y: plan.target.offsetY))

        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: plan.videoTrack)
        layerInstruction.setTransform(finalTransform, at: .zero)

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: plan.duration)
        instruction.layerInstructions = [layerInstruction]
        instruction.backgroundColor = CGColor(gray: 0, alpha: 1)

        let composition = AVMutableVideoComposition()
        composition.renderSize = CGSize(width: plan.target.width, height: plan.target.height)
        composition.frameDuration = CMTime(seconds: 1.0 / plan.effectiveFPS, preferredTimescale: 60_000)
        composition.instructions = [instruction]
        return composition
    }

    private func makeVideoOutputSettings(writer: AVAssetWriter) throws -> [String: Any] {
        let isHEVC = plan.outputCodec == "hevc"
        let codecType: AVVideoCodecType = isHEVC ? .hevc : .h264
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: plan.bitrateKbps * 1000,
            AVVideoMaxKeyFrameIntervalKey: max(1, Int((plan.effectiveFPS * 2).rounded())),
            AVVideoExpectedSourceFrameRateKey: Int(plan.effectiveFPS.rounded()),
        ]
        // AVFoundation has no HEVC profile-level constant in this SDK; H.264
        // High is safe for iOS playback. HEVC uses the encoder default profile.
        if !isHEVC {
            compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }

        let settings: [String: Any] = [
            AVVideoCodecKey: codecType,
            AVVideoWidthKey: plan.target.width,
            AVVideoHeightKey: plan.target.height,
            AVVideoCompressionPropertiesKey: compression,
        ]
        // On iOS, AVAssetWriter chooses the hardware VideoToolbox encoder when
        // one is available; AVVideoEncoderSpecificationKey is macOS-only.
        requestedHardware = plan.hardwareMode != .off
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else {
            throw JobFailure(
                code: "ENCODER_SETTINGS_UNSUPPORTED",
                message: "This device rejected \(plan.outputCodec.uppercased()) at \(plan.target.width)x\(plan.target.height) with the requested bitrate.",
                retryable: false
            )
        }
        return settings
    }

    // MARK: Pump callbacks (on queue)

    fileprivate func sampleAppended(kind: PumpKind, pts: CMTime) {
        guard kind == .video, !resolvedOnQueue else { return }
        let seconds = pts.seconds
        guard seconds.isFinite else { return }
        let bounded = min(plan.durationSeconds, max(0, seconds))
        if bounded > highestMediaSeconds {
            highestMediaSeconds = bounded
        }
        let now = CACurrentMediaTime()
        let elapsed = max(0.0001, now - startWall)
        let isLast = highestMediaSeconds >= plan.durationSeconds
        if isLast || highestMediaSeconds - lastReportedMedia >= 0.2 || now - lastReportedWall >= 0.25 {
            lastReportedMedia = highestMediaSeconds
            lastReportedWall = now
            let speed = highestMediaSeconds / elapsed
            let remaining = max(0, plan.durationSeconds - highestMediaSeconds)
            let eta = speed > 0.0001 ? remaining / speed : nil
            progress(
                EncodingProgressUpdate(
                    mediaSeconds: highestMediaSeconds,
                    totalSeconds: plan.durationSeconds,
                    speed: speed,
                    etaSeconds: eta,
                    elapsedSeconds: elapsed
                )
            )
        }
    }

    fileprivate func pumpFinished(_ kind: PumpKind) {
        guard !resolvedOnQueue, !finishing else { return }
        pendingPumps -= 1
        if pendingPumps <= 0 {
            finishWriting()
        }
    }

    fileprivate func pumpFailed(_ kind: PumpKind) {
        guard !resolvedOnQueue else { return }
        resolvedOnQueue = true
        pumps.forEach { $0.stopRequesting() }
        reader?.cancelReading()
        if let writer, writer.status == .writing { writer.cancelWriting() }
        let description = writer?.error?.localizedDescription ?? reader?.error?.localizedDescription ?? "The encoder failed while processing samples."
        let code = kind == .video ? "VIDEO_ENCODING_FAILED" : "AUDIO_ENCODING_FAILED"
        resolve(.failure(JobFailure(code: code, message: description, retryable: false)))
    }

    private func finishWriting() {
        guard !finishing, !resolvedOnQueue, let writer else { return }
        finishing = true
        let duration = plan.durationSeconds
        let elapsed = max(0.0001, CACurrentMediaTime() - startWall)
        progress(
            EncodingProgressUpdate(
                mediaSeconds: duration,
                totalSeconds: duration,
                speed: duration / elapsed,
                etaSeconds: 0,
                elapsedSeconds: elapsed
            )
        )
        writer.finishWriting { [weak self] in
            guard let self else { return }
            self.queue.async {
                self.finishCompleted()
            }
        }
    }

    private func finishCompleted() {
        guard !resolvedOnQueue else { return }
        if isCancelled {
            handleCancellation()
            return
        }
        guard let writer, let reader else {
            resolve(.failure(JobFailure(code: "ENCODER_SETUP_FAILED", message: "Encoder state was lost.", retryable: false)))
            return
        }
        if writer.status != .completed {
            let description = writer.error?.localizedDescription ?? "AVAssetWriter did not complete."
            resolve(.failure(JobFailure(code: "ENCODING_FAILED", message: description, retryable: false)))
            return
        }
        if reader.status == .failed || reader.status == .cancelled {
            let description = reader.error?.localizedDescription ?? "AVAssetReader stopped unexpectedly."
            resolve(.failure(JobFailure(code: "DECODING_FAILED", message: description, retryable: false)))
            return
        }
        let outcome = EncodingOutcome(
            outputURL: plan.outputURL,
            width: plan.target.width,
            height: plan.target.height,
            bitrateKbps: plan.isPassthrough ? nil : plan.bitrateKbps,
            durationSeconds: plan.durationSeconds,
            hasAudio: plan.expectsAudio,
            videoCodec: plan.outputCodec == "copy" ? (plan.sourceVideoCodec ?? "copy") : plan.outputCodec,
            hardwareSpecRequested: requestedHardware
        )
        resolve(.success(outcome))
    }
}
