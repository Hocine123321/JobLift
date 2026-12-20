import Foundation
import SwiftUI

/// How JobLift picks its palette. Automatic follows the iPhone's appearance
/// setting, Day forces the light paper palette, Dark keeps the console look.
enum AppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return "Automatic"
        case .light: return "Day"
        case .dark: return "Dark"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// User-tunable worker policy. Every change is persisted immediately and tells
/// the worker engine to re-register its capabilities with the PC.
@MainActor
final class AppSettings: ObservableObject {
    @Published var maxResolution: ResolutionLimit {
        didSet { persistAndNotify() }
    }
    @Published var preferredCodec: PreferredCodec {
        didSet { persistAndNotify() }
    }
    @Published var hardwareEncodingMode: HardwareEncodingMode {
        didSet { persistAndNotify() }
    }
    @Published var adaptiveThermalManagement: Bool {
        didSet { persistAndNotify() }
    }
    @Published var pauseOnLowBattery: Bool {
        didSet { persistAndNotify() }
    }
    @Published var wifiOnlyTransfer: Bool {
        didSet { persistAndNotify() }
    }
    @Published var keepScreenAwake: Bool {
        didSet { persistAndNotify() }
    }
    @Published var autoAcceptJobs: Bool {
        didSet { persistAndNotify() }
    }
    /// Appearance is a local display choice, so it is persisted without
    /// re-registering worker capabilities with the PC.
    @Published var appearance: AppearanceMode {
        didSet { persistAppearance() }
    }
    /// Live Activity is display-only too, so it does not touch registration.
    @Published var liveActivityEnabled: Bool {
        didSet { persistLiveActivity() }
    }
    /// Hold a silent audio background session so the worker keeps encoding
    /// while the app is in the background.
    @Published var backgroundKeepAlive: Bool {
        didSet { persistBackgroundKeepAlive() }
    }
    /// Let the PC ask this iPhone for web page screenshots.
    @Published var allowWebShots: Bool {
        didSet { persistAndNotify() }
    }
    /// Let the PC ask this iPhone to serve a site archive over LAN HTTP.
    @Published var allowSiteServe: Bool {
        didSet { persistAndNotify() }
    }
    /// Let the PC open a page for a person to browse and capture.
    @Published var allowSiteView: Bool {
        didSet { persistAndNotify() }
    }

    /// Called after any setting changes. WorkerEngine installs this hook.
    var onChange: (() -> Void)?

    private var loading = true

    static let lowBatteryThreshold: Double = 0.20
    static let minimumFreeStorageBytes: Int64 = 1_000_000_000

    init(defaults: UserDefaults = .standard) {
        let store = defaults
        maxResolution = ResolutionLimit(rawValue: store.string(forKey: Keys.maxResolution) ?? "") ?? .p1080
        preferredCodec = PreferredCodec(rawValue: store.string(forKey: Keys.preferredCodec) ?? "") ?? .hevc
        hardwareEncodingMode = HardwareEncodingMode(rawValue: store.string(forKey: Keys.hardwareMode) ?? "") ?? .prefer
        adaptiveThermalManagement = AppSettings.readBool(store, Keys.adaptiveThermal, default: true)
        pauseOnLowBattery = AppSettings.readBool(store, Keys.pauseOnLowBattery, default: true)
        wifiOnlyTransfer = AppSettings.readBool(store, Keys.wifiOnly, default: true)
        keepScreenAwake = AppSettings.readBool(store, Keys.keepAwake, default: true)
        autoAcceptJobs = AppSettings.readBool(store, Keys.autoAccept, default: true)
        appearance = AppearanceMode(rawValue: store.string(forKey: Keys.appearance) ?? "") ?? .dark
        liveActivityEnabled = AppSettings.readBool(store, Keys.liveActivity, default: true)
        backgroundKeepAlive = AppSettings.readBool(store, Keys.backgroundKeepAlive, default: true)
        allowWebShots = AppSettings.readBool(store, Keys.allowWebShots, default: true)
        allowSiteServe = AppSettings.readBool(store, Keys.allowSiteServe, default: true)
        allowSiteView = AppSettings.readBool(store, Keys.allowSiteView, default: true)
        loading = false
    }

    var maxLongEdge: Int? { maxResolution.edges?.long }
    var maxShortEdge: Int? { maxResolution.edges?.short }

    /// Thermal and Low Power Mode adapt the encoder bitrate target down without
    /// changing the requested resolution or codec.
    func adaptiveBitrateScale(thermal: ProcessInfo.ThermalState, lowPowerMode: Bool) -> Double {
        guard adaptiveThermalManagement else { return lowPowerMode ? 0.85 : 1.0 }
        var scale: Double
        switch thermal {
        case .nominal: scale = 1.0
        case .fair: scale = 0.9
        case .serious: scale = 0.65
        case .critical: scale = 0.4
        @unknown default: scale = 0.8
        }
        if lowPowerMode { scale *= 0.75 }
        return min(1.0, max(0.35, scale))
    }

    func isThermallyThrottled(thermal: ProcessInfo.ThermalState) -> Bool {
        adaptiveThermalManagement && (thermal == .serious || thermal == .critical)
    }

    func isBatteryLow(battery: Double, charging: Bool) -> Bool {
        pauseOnLowBattery && !charging && battery >= 0 && battery < AppSettings.lowBatteryThreshold
    }

    /// Minimum free space worth requiring before downloading an input and
    /// writing an output. Encoding streams to disk, so twice the input plus a
    /// reserve is a conservative bound when the output size is not yet known.
    static func requiredWorkingBytes(inputBytes: Int64) -> Int64 {
        let doubled = inputBytes.multipliedReportingOverflow(by: 2)
        let base = doubled.overflow ? Int64.max / 2 : doubled.partialValue
        let withReserve = base.addingReportingOverflow(256 * 1024 * 1024)
        let value = withReserve.overflow ? Int64.max / 2 : withReserve.partialValue
        return max(512 * 1024 * 1024, value)
    }

    private func persistAndNotify() {
        guard !loading else { return }
        let store = UserDefaults.standard
        store.set(maxResolution.rawValue, forKey: Keys.maxResolution)
        store.set(preferredCodec.rawValue, forKey: Keys.preferredCodec)
        store.set(hardwareEncodingMode.rawValue, forKey: Keys.hardwareMode)
        store.set(adaptiveThermalManagement, forKey: Keys.adaptiveThermal)
        store.set(pauseOnLowBattery, forKey: Keys.pauseOnLowBattery)
        store.set(wifiOnlyTransfer, forKey: Keys.wifiOnly)
        store.set(keepScreenAwake, forKey: Keys.keepAwake)
        store.set(autoAcceptJobs, forKey: Keys.autoAccept)
        store.set(allowWebShots, forKey: Keys.allowWebShots)
        store.set(allowSiteServe, forKey: Keys.allowSiteServe)
        store.set(allowSiteView, forKey: Keys.allowSiteView)
        onChange?()
    }

    private func persistAppearance() {
        guard !loading else { return }
        UserDefaults.standard.set(appearance.rawValue, forKey: Keys.appearance)
    }

    private func persistLiveActivity() {
        guard !loading else { return }
        UserDefaults.standard.set(liveActivityEnabled, forKey: Keys.liveActivity)
    }

    private func persistBackgroundKeepAlive() {
        guard !loading else { return }
        UserDefaults.standard.set(backgroundKeepAlive, forKey: Keys.backgroundKeepAlive)
    }

    private static func readBool(_ store: UserDefaults, _ key: String, default fallback: Bool) -> Bool {
        guard store.object(forKey: key) != nil else { return fallback }
        return store.bool(forKey: key)
    }

    private enum Keys {
        static let maxResolution = "rendernode.settings.maxResolution"
        static let preferredCodec = "rendernode.settings.preferredCodec"
        static let hardwareMode = "rendernode.settings.hardwareMode"
        static let adaptiveThermal = "rendernode.settings.adaptiveThermal"
        static let pauseOnLowBattery = "rendernode.settings.pauseOnLowBattery"
        static let wifiOnly = "rendernode.settings.wifiOnly"
        static let keepAwake = "rendernode.settings.keepAwake"
        static let autoAccept = "rendernode.settings.autoAccept"
        static let appearance = "rendernode.settings.appearance"
        static let liveActivity = "rendernode.settings.liveActivity"
        static let backgroundKeepAlive = "rendernode.settings.backgroundKeepAlive"
        static let allowWebShots = "rendernode.settings.allowWebShots"
        static let allowSiteServe = "rendernode.settings.allowSiteServe"
        static let allowSiteView = "rendernode.settings.allowSiteView"
    }
}
