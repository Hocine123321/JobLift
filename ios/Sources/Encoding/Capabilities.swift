import Foundation
import AVFoundation
import VideoToolbox
import CoreMedia
import UIKit

/// One encoder reported by VideoToolbox at runtime.
struct RuntimeEncoder: Equatable, Identifiable {
    let codec: String
    let hardware: Bool
    let id: String
    let name: String
    var identifiableKey: String { "\(codec)-\(id)-\(hardware)" }
    var idValue: String { identifiableKey }
}

/// Runtime capability discovery. Nothing about codec support is hard-coded per
/// device model: the encoder list and hardware decode support are queried from
/// VideoToolbox each time capabilities are built.
enum CapabilitiesService {
    static let supportedCodecs = ["h264", "hevc"]

    static func codecName(for type: CMVideoCodecType) -> String? {
        switch type {
        case kCMVideoCodecType_H264: return "h264"
        case kCMVideoCodecType_HEVC: return "hevc"
        default: return nil
        }
    }

    static func codecType(for name: String) -> CMVideoCodecType? {
        switch name.lowercased() {
        case "h264": return kCMVideoCodecType_H264
        case "hevc": return kCMVideoCodecType_HEVC
        default: return nil
        }
    }

    /// Query VideoToolbox for all H.264/HEVC encoders currently available.
    static func queryEncoders() -> [RuntimeEncoder] {
        var list: CFArray?
        let status = VTCopyVideoEncoderList(nil, &list)
        guard status == noErr, let list else { return [] }
        let array = list as NSArray
        var encoders: [RuntimeEncoder] = []
        for case let entry as NSDictionary in array {
            guard let codecNumber = entry[kVTVideoEncoderList_CodecType as String] as? NSNumber else {
                continue
            }
            let type = CMVideoCodecType(codecNumber.uint32Value)
            guard let codec = codecName(for: type) else { continue }
            let hardware: Bool
            if let value = entry[kVTVideoEncoderList_IsHardwareAccelerated as String] as? NSNumber {
                hardware = value.boolValue
            } else if let value = entry[kVTVideoEncoderList_IsHardwareAccelerated as String] as? Bool {
                hardware = value
            } else {
                hardware = false
            }
            let encoderID = entry[kVTVideoEncoderList_EncoderID as String] as? String ?? ""
            let display = entry[kVTVideoEncoderList_DisplayName as String] as? String
            let encoderName = entry[kVTVideoEncoderList_EncoderName as String] as? String
            encoders.append(
                RuntimeEncoder(
                    codec: codec,
                    hardware: hardware,
                    id: encoderID,
                    name: encoderName ?? display ?? encoderID
                )
            )
        }
        return encoders
    }

    static func hardwareDecodeSupport() -> [String: Bool] {
        [
            "h264": VTIsHardwareDecodeSupported(kCMVideoCodecType_H264),
            "hevc": VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC),
        ]
    }

    /// Build the capability document sent to the PC.
    static func makeCapabilities(
        encoders: [RuntimeEncoder],
        hardwareDecode: [String: Bool],
        hardwareMode: HardwareEncodingMode,
        maxLongEdge: Int?,
        maxShortEdge: Int?,
        preferredCodec: String?,
        thermalState: String,
        lowPowerMode: Bool,
        deviceModel: String,
        osVersion: String,
        appVersion: String
    ) -> WorkerCapabilities {
        var codecs: [String: WorkerCapabilities.CodecCapability] = [:]
        for name in supportedCodecs {
            let matching = encoders.filter { $0.codec == name }
            let hardwareAvailable = matching.contains { $0.hardware }
            let anyAvailable = !matching.isEmpty
            let hardwareEncode: Bool
            let canEncode: Bool
            switch hardwareMode {
            case .prefer:
                hardwareEncode = hardwareAvailable
                canEncode = anyAvailable
            case .require:
                hardwareEncode = hardwareAvailable
                canEncode = hardwareAvailable
            case .off:
                hardwareEncode = false
                canEncode = anyAvailable
            }
            codecs[name] = WorkerCapabilities.CodecCapability(
                encode: canEncode,
                hardwareEncode: hardwareEncode,
                decode: true,
                hardwareDecode: hardwareDecode[name] ?? false
            )
        }
        let encoderInfos = encoders.map {
            WorkerCapabilities.EncoderInfo(codec: $0.codec, hardware: $0.hardware, id: $0.id, name: $0.name)
        }
        return WorkerCapabilities(
            codecs: codecs,
            encoders: encoderInfos,
            supportsMux: true,
            hardwareEncodingMode: hardwareMode.rawValue,
            hardwareOnly: hardwareMode == .require,
            maxLongEdge: maxLongEdge,
            maxShortEdge: maxShortEdge,
            preferredCodec: preferredCodec,
            thermalState: thermalState,
            lowPowerMode: lowPowerMode,
            deviceModel: deviceModel,
            osVersion: osVersion,
            appVersion: appVersion
        )
    }

    @MainActor
    static func detect(settings: AppSettings, environment: EnvironmentMonitor) -> WorkerCapabilities {
        makeCapabilities(
            encoders: queryEncoders(),
            hardwareDecode: hardwareDecodeSupport(),
            hardwareMode: settings.hardwareEncodingMode,
            maxLongEdge: settings.maxLongEdge,
            maxShortEdge: settings.maxShortEdge,
            preferredCodec: settings.preferredCodec.rawValue,
            thermalState: environment.thermalStateCode,
            lowPowerMode: environment.lowPowerMode,
            deviceModel: deviceModelIdentifier(),
            osVersion: UIDevice.current.systemVersion,
            appVersion: appVersion()
        )
    }

    /// VideoToolbox encoder specification for AVAssetWriter output settings.
    static func encoderSpecification(mode: HardwareEncodingMode, requireHardware: Bool) -> [String: Any]? {
        if mode == .off && !requireHardware {
            return nil
        }
        var specification: [String: Any] = [:]
        if requireHardware || mode == .require {
            specification[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String] = true
        } else if mode == .prefer {
            specification[kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String] = true
        }
        return specification.isEmpty ? nil : specification
    }

    static func appVersion() -> String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.1.0"
    }

    static func deviceModelIdentifier() -> String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"], !simulated.isEmpty {
            return simulated
        }
        var systemInfo = utsname()
        uname(&systemInfo)
        let mirror = Mirror(reflecting: systemInfo.machine)
        let identifier = mirror.children.reduce(into: "") { result, element in
            guard let value = element.value as? Int8, value != 0 else { return }
            result.append(Character(UnicodeScalar(UInt8(value))))
        }
        return identifier.isEmpty ? UIDevice.current.model : identifier
    }
}
