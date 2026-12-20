import Foundation
import CoreGraphics

struct TargetGeometry: Equatable {
    let width: Int
    let height: Int
    let scale: CGFloat
    let offsetX: CGFloat
    let offsetY: CGFloat
    let orientedWidth: CGFloat
    let orientedHeight: CGFloat
}

/// Validation the iPhone performs before it accepts a lease and again against
/// the real media file after download. The PC remains the master, but a phone
/// never silently runs a job it cannot execute correctly.
enum JobValidation {
    static let presets: [String: (long: Int, short: Int)] = [
        "480p": (854, 480),
        "720p": (1280, 720),
        "1080p": (1920, 1080),
        "1440p": (2560, 1440),
        "2160p": (3840, 2160),
    ]

    /// Returns `(longEdge, shortEdge)` for numeric targets, or nil for `source`.
    static func resolutionEdges(for value: String) throws -> (long: Int, short: Int)? {
        let raw = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if raw == "source" { return nil }
        if let preset = presets[raw] { return preset }
        let parts = raw.split(separator: "x", omittingEmptySubsequences: false)
        guard parts.count == 2, let width = Int(parts[0]), let height = Int(parts[1]) else {
            throw JobFailure(
                code: "INVALID_RESOLUTION",
                message: "Unsupported target resolution '\(value)'.",
                retryable: false
            )
        }
        guard (16...7680).contains(width), (16...7680).contains(height),
              width % 2 == 0, height % 2 == 0 else {
            throw JobFailure(
                code: "INVALID_RESOLUTION",
                message: "Custom resolution must have even edges between 16 and 7680.",
                retryable: false
            )
        }
        return (max(width, height), min(width, height))
    }

    static func evenDimension(_ value: CGFloat) -> Int {
        let rounded = Int(value.rounded())
        let even = rounded - (rounded % 2)
        return max(2, even)
    }

    static func orientedSize(naturalSize: CGSize, preferredTransform: CGAffineTransform) -> CGSize {
        let rect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        return CGSize(width: abs(rect.width).rounded(), height: abs(rect.height).rounded())
    }

    /// Compute the output frame size and aspect-fit transform inputs.
    ///
    /// Presets use the long/short edges so a portrait 1080p project becomes
    /// 1080x1920 rather than being squeezed into a landscape box. Custom WxH
    /// uses the literal box. The source image is always aspect-fit inside it.
    static func targetGeometry(
        resolution: String,
        naturalSize: CGSize,
        preferredTransform: CGAffineTransform,
        allowUpscale: Bool
    ) throws -> TargetGeometry {
        let oriented = orientedSize(naturalSize: naturalSize, preferredTransform: preferredTransform)
        guard oriented.width >= 2, oriented.height >= 2 else {
            throw JobFailure(code: "INVALID_INPUT", message: "The source video has invalid dimensions.", retryable: false)
        }
        let raw = resolution.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let targetWidth: Int
        let targetHeight: Int

        if raw == "source" {
            targetWidth = evenDimension(oriented.width)
            targetHeight = evenDimension(oriented.height)
        } else if let preset = presets[raw] {
            if oriented.width >= oriented.height {
                targetWidth = preset.long
                targetHeight = preset.short
            } else {
                targetWidth = preset.short
                targetHeight = preset.long
            }
        } else {
            let parts = raw.split(separator: "x", omittingEmptySubsequences: false)
            guard parts.count == 2,
                  let width = Int(parts[0]),
                  let height = Int(parts[1]),
                  (16...7680).contains(width), (16...7680).contains(height),
                  width % 2 == 0, height % 2 == 0 else {
                throw JobFailure(
                    code: "INVALID_RESOLUTION",
                    message: "Unsupported target resolution '\(resolution)'.",
                    retryable: false
                )
            }
            targetWidth = width
            targetHeight = height
        }

        var scale = min(CGFloat(targetWidth) / oriented.width, CGFloat(targetHeight) / oriented.height)
        if !allowUpscale {
            scale = min(scale, 1.0)
        }
        guard scale.isFinite, scale > 0 else {
            throw JobFailure(code: "INVALID_RESOLUTION", message: "Cannot fit the source into the target box.", retryable: false)
        }
        let offsetX = (CGFloat(targetWidth) - oriented.width * scale) / 2
        let offsetY = (CGFloat(targetHeight) - oriented.height * scale) / 2
        return TargetGeometry(
            width: targetWidth,
            height: targetHeight,
            scale: scale,
            offsetX: offsetX.rounded(),
            offsetY: offsetY.rounded(),
            orientedWidth: oriented.width,
            orientedHeight: oriented.height
        )
    }

    @MainActor
    static func validate(job: LeaseJob, settings: AppSettings, capabilities: WorkerCapabilities) throws {
        if let kind = job.webKind {
            try validateWebJob(job: job, kind: kind, settings: settings, capabilities: capabilities)
            return
        }
        let codec = job.codec.lowercased()
        let resolution = job.resolution.lowercased()

        guard ["h264", "hevc", "copy"].contains(codec) else {
            throw JobFailure(code: "UNSUPPORTED_CODEC", message: "Unsupported codec '\(job.codec)'.", retryable: false)
        }

        if codec == "copy" {
            guard capabilities.supportsMux else {
                throw JobFailure(code: "UNSUPPORTED_MUX", message: "This device cannot remux with AVAssetWriter.", retryable: false)
            }
            guard resolution == "source" else {
                throw JobFailure(code: "INVALID_JOB", message: "Remux jobs cannot change resolution.", retryable: false)
            }
            guard job.targetFPS == nil else {
                throw JobFailure(code: "INVALID_JOB", message: "Remux jobs cannot change frame rate.", retryable: false)
            }
            guard job.quality == nil, job.videoBitrateKbps == nil else {
                throw JobFailure(code: "INVALID_JOB", message: "Remux jobs cannot request video quality or bitrate settings.", retryable: false)
            }
            guard !job.requireHardware else {
                throw JobFailure(code: "INVALID_JOB", message: "Remux jobs do not use a video encoder.", retryable: false)
            }
        } else {
            guard let capability = capabilities.codecs[codec], capability.encode else {
                throw JobFailure(
                    code: "UNSUPPORTED_CODEC",
                    message: "No \(codec == "hevc" ? "HEVC" : "H.264") encoder is available on this device.",
                    retryable: false
                )
            }
            let needsHardware = job.requireHardware || settings.hardwareEncodingMode == .require
            if needsHardware && !capability.hardwareEncode {
                throw JobFailure(
                    code: "HARDWARE_ENCODER_UNAVAILABLE",
                    message: "A hardware \(codec == "hevc" ? "HEVC" : "H.264") encoder is required but was not found.",
                    retryable: false
                )
            }
            if job.requireHardware && settings.hardwareEncodingMode == .off {
                throw JobFailure(
                    code: "HARDWARE_ENCODER_DISABLED",
                    message: "This job requires hardware encoding, but this phone is set to software only.",
                    retryable: false
                )
            }
            if let quality = job.quality?.lowercased(), !["low", "medium", "high"].contains(quality) {
                throw JobFailure(code: "INVALID_JOB", message: "Unknown quality preset '\(quality)'.", retryable: false)
            }
            if let bitrate = job.videoBitrateKbps, bitrate <= 0 {
                throw JobFailure(code: "INVALID_JOB", message: "Video bitrate must be positive.", retryable: false)
            }
            if job.targetFPS == nil && codec != "copy" {
                // source frame rate is always valid
            }
        }

        if let edges = try resolutionEdges(for: resolution), let limit = settings.maxResolution.edges {
            if edges.long > limit.long || edges.short > limit.short {
                throw JobFailure(
                    code: "RESOLUTION_LIMIT",
                    message: "The job asks for \(resolution), above this phone's \(settings.maxResolution.label) limit.",
                    retryable: false
                )
            }
        }

        if let fps = job.targetFPS {
            guard fps > 0, fps <= 120 else {
                throw JobFailure(code: "INVALID_JOB", message: "Target frame rate must be between 1 and 120 fps.", retryable: false)
            }
        }

        switch job.audio.mode {
        case .aac:
            if let bitrate = job.audio.bitrateKbps, !(16...512).contains(bitrate) {
                throw JobFailure(code: "INVALID_JOB", message: "AAC audio bitrate must be between 16 and 512 kbps.", retryable: false)
            }
            if let channels = job.audio.channels, !(1...2).contains(channels) {
                throw JobFailure(code: "INVALID_AUDIO", message: "This version supports mono or stereo AAC output.", retryable: false)
            }
        case .copy, .none:
            break
        }
    }

    /// Validates a web job's spec and the matching capability before the
    /// phone touches the network. The PC already validated the same rules.
    @MainActor
    private static func validateWebJob(
        job: LeaseJob,
        kind: WebJobKind,
        settings: AppSettings,
        capabilities: WorkerCapabilities
    ) throws {
        switch kind {
        case .webShot:
            guard capabilities.supportsShot, settings.allowWebShots else {
                throw JobFailure(
                    code: "UNSUPPORTED_JOB",
                    message: "This iPhone is not accepting web screenshot jobs.",
                    retryable: false
                )
            }
            let spec = try WebShotSpec(spec: job.spec ?? [:])
            let expectedExtension = spec.format.fileExtension
            let name = job.output.name.lowercased()
            guard name.hasSuffix(".\(expectedExtension)") || (spec.format == .jpeg && name.hasSuffix(".jpeg")) else {
                throw JobFailure(
                    code: "INVALID_JOB",
                    message: "The output name '\(job.output.name)' does not match \(spec.format.rawValue).",
                    retryable: false
                )
            }
        case .serve:
            guard capabilities.supportsServe, settings.allowSiteServe else {
                throw JobFailure(
                    code: "UNSUPPORTED_JOB",
                    message: "This iPhone is not accepting local site server jobs.",
                    retryable: false
                )
            }
            guard !job.input.name.isEmpty, job.input.name.lowercased().hasSuffix(".zip") else {
                throw JobFailure(
                    code: "INVALID_INPUT",
                    message: "A serve job needs an uploaded .zip site archive.",
                    retryable: false
                )
            }
            guard job.input.sizeBytes > 0 else {
                throw JobFailure(
                    code: "INVALID_INPUT",
                    message: "The site archive upload is empty.",
                    retryable: false
                )
            }
            _ = try ServeSpec(spec: job.spec ?? [:])
        case .view:
            guard capabilities.supportsView, settings.allowSiteView else {
                throw JobFailure(
                    code: "UNSUPPORTED_JOB",
                    message: "This iPhone is not accepting live view jobs.",
                    retryable: false
                )
            }
            _ = try ViewSpec(spec: job.spec ?? [:])
        }
    }
}

enum BitrateCalculator {
    /// Quality-preset bitrate target in kbps. AVFoundation exposes average
    /// bitrate rather than CRF, so quality presets are bits-per-pixel targets
    /// scaled by resolution and frame rate.
    static func bitrateKbps(
        job: LeaseJob,
        width: Int,
        height: Int,
        fps: Double,
        thermalScale: Double
    ) -> Int {
        let scale = min(1.0, max(0.25, thermalScale))
        let base: Double
        if let explicit = job.videoBitrateKbps, explicit > 0 {
            base = Double(explicit)
        } else {
            let bpp: Double
            switch (job.quality ?? "medium").lowercased() {
            case "low": bpp = 1.5
            case "high": bpp = 6.0
            default: bpp = 3.0
            }
            let referenceFPS = min(120, max(1, fps.isFinite && fps > 0 ? fps : 30))
            base = Double(width) * Double(height) * bpp * (referenceFPS / 30.0) / 1000.0
        }
        let adjusted = base * scale
        let ceiling = job.codec == "hevc" ? 100_000.0 : 120_000.0
        return Int(min(ceiling, max(100, adjusted)).rounded())
    }
}
