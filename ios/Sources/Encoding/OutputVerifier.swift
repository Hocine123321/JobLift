import Foundation
import AVFoundation
import CoreMedia

struct OutputExpectation: Equatable {
    let codec: String          // h264, hevc, or copy
    let width: Int?
    let height: Int?
    let expectedDuration: Double?
    let expectsAudio: Bool
}

struct VerifiedOutput: Equatable {
    let fileSize: Int64
    let durationSeconds: Double
    let width: Int
    let height: Int
    let videoCodec: String?
    let hasAudio: Bool
}

/// Final gate before upload. A job is never reported complete unless
/// AVFoundation can open the file, it contains a decodable video track with the
/// expected shape/duration, and expected audio is present.
enum OutputVerifier {
    static func codecName(for subtype: FourCharCode) -> String? {
        switch subtype {
        case kCMVideoCodecType_H264: return "h264"
        case kCMVideoCodecType_HEVC: return "hevc"
        default: return nil
        }
    }

    static func verify(outputURL: URL, expectation: OutputExpectation) async throws -> VerifiedOutput {
        let path = outputURL.path
        guard FileManager.default.fileExists(atPath: path) else {
            throw JobFailure(code: "OUTPUT_MISSING", message: "The encoder did not produce an output file.", retryable: false)
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard fileSize > 0 else {
            throw JobFailure(code: "OUTPUT_EMPTY", message: "The encoder produced an empty file.", retryable: false)
        }

        let asset = AVURLAsset(url: outputURL)
        let playable: Bool
        let duration: CMTime
        let videoTracks: [AVAssetTrack]
        let audioTracks: [AVAssetTrack]
        do {
            playable = try await asset.load(.isPlayable)
            duration = try await asset.load(.duration)
            videoTracks = try await asset.loadTracks(withMediaType: .video)
            audioTracks = try await asset.loadTracks(withMediaType: .audio)
        } catch {
            throw JobFailure(
                code: "OUTPUT_UNREADABLE",
                message: "AVFoundation could not open the output: \(error.localizedDescription)",
                retryable: false
            )
        }
        guard playable else {
            throw JobFailure(code: "OUTPUT_NOT_PLAYABLE", message: "The output is not playable.", retryable: false)
        }
        guard duration.isValid, duration.isNumeric, duration.seconds.isFinite, duration.seconds > 0 else {
            throw JobFailure(code: "OUTPUT_INVALID_DURATION", message: "The output has no usable duration.", retryable: false)
        }
        guard let videoTrack = videoTracks.first else {
            throw JobFailure(code: "OUTPUT_NO_VIDEO", message: "The output has no video track.", retryable: false)
        }

        let naturalSize: CGSize
        let preferredTransform: CGAffineTransform
        let formatDescriptions: [CMFormatDescription]
        do {
            naturalSize = try await videoTrack.load(.naturalSize)
            preferredTransform = try await videoTrack.load(.preferredTransform)
            formatDescriptions = try await videoTrack.load(.formatDescriptions)
        } catch {
            throw JobFailure(
                code: "OUTPUT_UNREADABLE",
                message: "Could not read the output video track: \(error.localizedDescription)",
                retryable: false
            )
        }

        let subtype: FourCharCode? = formatDescriptions.first.map {
            CMFormatDescriptionGetMediaSubType($0)
        }
        let detectedCodec = subtype.flatMap { codecName(for: $0) }
        let expectedCodec = expectation.codec.lowercased()
        if expectedCodec == "copy" {
            guard detectedCodec != nil else {
                throw JobFailure(
                    code: "OUTPUT_CODEC_MISMATCH",
                    message: "The remuxed file does not contain an H.264 or HEVC video track.",
                    retryable: false
                )
            }
        } else if detectedCodec != expectedCodec {
            throw JobFailure(
                code: "OUTPUT_CODEC_MISMATCH",
                message: "Expected \(expectedCodec.uppercased()) but the output contains \(detectedCodec?.uppercased() ?? "an unknown codec").",
                retryable: false
            )
        }

        let oriented = JobValidation.orientedSize(naturalSize: naturalSize, preferredTransform: preferredTransform)
        let outWidth = Int(oriented.width.rounded())
        let outHeight = Int(oriented.height.rounded())
        if expectedCodec != "copy" {
            if let expectedWidth = expectation.width, let expectedHeight = expectation.height {
                let tolerance = 2
                if abs(outWidth - expectedWidth) > tolerance || abs(outHeight - expectedHeight) > tolerance {
                    throw JobFailure(
                        code: "OUTPUT_DIMENSION_MISMATCH",
                        message: "Output is \(outWidth)x\(outHeight), expected \(expectedWidth)x\(expectedHeight).",
                        retryable: false
                    )
                }
            }
        }

        let hasAudio = !audioTracks.isEmpty
        if expectation.expectsAudio && !hasAudio {
            throw JobFailure(code: "OUTPUT_MISSING_AUDIO", message: "The output is missing its audio track.", retryable: false)
        }

        if let expectedDuration = expectation.expectedDuration, expectedDuration > 0 {
            let tolerance = max(0.5, expectedDuration * 0.02)
            if abs(duration.seconds - expectedDuration) > tolerance {
                throw JobFailure(
                    code: "OUTPUT_DURATION_MISMATCH",
                    message: "Output duration \(String(format: "%.2f", duration.seconds))s does not match the input \(String(format: "%.2f", expectedDuration))s.",
                    retryable: false
                )
            }
        }

        return VerifiedOutput(
            fileSize: fileSize,
            durationSeconds: duration.seconds,
            width: outWidth,
            height: outHeight,
            videoCodec: detectedCodec,
            hasAudio: hasAudio
        )
    }
}
