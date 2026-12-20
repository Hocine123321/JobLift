import Foundation
import UIKit
import Network

/// Live device health: thermal pressure, battery, Low Power Mode, storage and
/// whether transfers are currently allowed by the Wi-Fi-only setting.
@MainActor
final class EnvironmentMonitor: ObservableObject {
    @Published private(set) var thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    @Published private(set) var batteryLevel: Double = -1
    @Published private(set) var isCharging: Bool = false
    @Published private(set) var lowPowerMode: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled
    @Published private(set) var freeDiskBytes: Int64 = 0
    @Published private(set) var workDirectoryBytes: Int64 = 0
    @Published private(set) var isOnWiFi: Bool = true
    @Published private(set) var isNetworkSatisfied: Bool = true
    @Published private(set) var networkLabel: String = "Checking network"
    @Published private(set) var lastRefresh: Date = Date()

    private var observers: [NSObjectProtocol] = []
    private var timer: Timer?
    private let pathMonitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "app.rendernode.network-monitor")
    private var storageRefreshTask: Task<Void, Never>?

    static var workDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base.appendingPathComponent("RenderNode/Work", isDirectory: true)
    }

    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        refresh()
        observeNotifications()
        startNetworkMonitor()
        let timer = Timer(timeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    deinit {
        timer?.invalidate()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        pathMonitor.cancel()
        storageRefreshTask?.cancel()
    }

    var thermalLabel: String {
        switch thermalState {
        case .nominal: return "Nominal"
        case .fair: return "Fair"
        case .serious: return "Serious"
        case .critical: return "Critical"
        @unknown default: return "Unknown"
        }
    }

    var thermalStateCode: String {
        switch thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "nominal"
        }
    }

    var batteryLevelForServer: Double? {
        batteryLevel >= 0 ? min(1, max(0, batteryLevel)) : nil
    }

    var batteryText: String {
        guard batteryLevel >= 0 else { return "Unknown" }
        let percent = Int((batteryLevel * 100).rounded())
        return isCharging ? "\(percent)%, charging" : "\(percent)%"
    }

    var batterySymbol: String {
        guard batteryLevel >= 0 else { return "battery.0percent" }
        if isCharging { return "battery.100percent.bolt" }
        switch batteryLevel {
        case ..<0.15: return "battery.0percent"
        case ..<0.35: return "battery.25percent"
        case ..<0.60: return "battery.50percent"
        case ..<0.85: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    var thermalSymbol: String {
        switch thermalState {
        case .critical: return "thermometer.sun.fill"
        case .serious: return "thermometer.high"
        case .fair: return "thermometer.medium"
        default: return "thermometer.low"
        }
    }

    var storageText: String {
        freeDiskBytes > 0 ? "\(Format.bytes(freeDiskBytes)) free" : "Unavailable"
    }

    func refresh() {
        let process = ProcessInfo.processInfo
        thermalState = process.thermalState
        lowPowerMode = process.isLowPowerModeEnabled
        let device = UIDevice.current
        batteryLevel = Double(device.batteryLevel)
        switch device.batteryState {
        case .charging, .full:
            isCharging = true
        case .unplugged:
            isCharging = false
        default:
            isCharging = false
        }
        refreshStorage()
        lastRefresh = Date()
    }

    func refreshStorage() {
        let url = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        if let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let available = values.volumeAvailableCapacityForImportantUsage {
            freeDiskBytes = Int64(available)
        } else if let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
                  let available = values.volumeAvailableCapacity {
            freeDiskBytes = Int64(available)
        } else {
            freeDiskBytes = 0
        }
        let work = Self.workDirectory
        storageRefreshTask?.cancel()
        storageRefreshTask = Task { [weak self] in
            let size = await Task.detached(priority: .utility) { Self.directorySize(work) }.value
            guard !Task.isCancelled else { return }
            self?.workDirectoryBytes = size
        }
    }

    /// Remove every temporary job file. Completed outputs were already uploaded;
    /// the job history only keeps metadata.
    @discardableResult
    func clearWorkDirectory() -> Int64 {
        let work = Self.workDirectory
        let before = Self.directorySize(work)
        let fm = FileManager.default
        if let children = try? fm.contentsOfDirectory(at: work, includingPropertiesForKeys: nil) {
            for child in children {
                try? fm.removeItem(at: child)
            }
        }
        workDirectoryBytes = Self.directorySize(work)
        refreshStorage()
        return before
    }

    nonisolated static func directorySize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles]) else {
            return 0
        }
        var total: Int64 = 0
        for case let item as URL in enumerator {
            guard let values = try? item.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true else { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }

    private func observeNotifications() {
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            ProcessInfo.thermalStateDidChangeNotification,
            Notification.Name.NSProcessInfoPowerStateDidChange,
            UIDevice.batteryLevelDidChangeNotification,
            UIDevice.batteryStateDidChangeNotification,
        ]
        for name in names {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.refresh() }
            }
            observers.append(token)
        }
    }

    private func startNetworkMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            let cellular = path.usesInterfaceType(.cellular)
            let wifi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
            let label: String
            if !satisfied {
                label = "No network"
            } else if wifi {
                label = "Wi-Fi / wired"
            } else if cellular {
                label = "Cellular"
            } else {
                label = "Local network"
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isNetworkSatisfied = satisfied
                self.isOnWiFi = satisfied && !cellular
                self.networkLabel = label
            }
        }
        pathMonitor.start(queue: monitorQueue)
    }
}
