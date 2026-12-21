import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var environment: EnvironmentMonitor
    @EnvironmentObject private var history: JobHistoryStore
    @EnvironmentObject private var engine: WorkerEngine

    @State private var workerName: String = ""
    @State private var showClearAlert = false
    @State private var showForgetAlert = false
    @State private var clearedBytes: Int64?
    @State private var nameNotice: String?
    @FocusState private var nameFocused: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    PageHeader(
                        title: "Settings",
                        subtitle: "Policies for how this iPhone accepts and runs work."
                    )

                    settingGroup("Appearance") {
                        appearanceRow
                    }

                    settingGroup("Worker") {
                        nameRow
                        toggleRow(
                            title: "Accept jobs automatically",
                            detail: "When off, this phone stops claiming new work but keeps its pairing.",
                            isOn: $settings.autoAcceptJobs
                        )
                        toggleRow(
                            title: "Keep screen awake while processing",
                            detail: "Only while JobLift is in the foreground.",
                            isOn: $settings.keepScreenAwake
                        )
                        toggleRow(
                            title: "Keep rendering in the background",
                            detail: "Keeps this iPhone encoding while the screen is locked or another app is open. JobLift asks iOS for a continued-processing task with its own Lock Screen progress; a silent audio loop is the fallback for jobs that start in the background. iOS can still stop it under memory pressure.",
                            isOn: $settings.backgroundKeepAlive
                        )
                        toggleRow(
                            title: "Live Activity",
                            detail: "Shows the active job on the Lock Screen and Dynamic Island while this iPhone runs it. The PC still schedules all work.",
                            isOn: $settings.liveActivityEnabled
                        )
                    }

                    settingGroup("Processing") {
                        menuRow(
                            title: "Maximum resolution",
                            value: settings.maxResolution.label
                        ) {
                            ForEach(ResolutionLimit.allCases) { item in
                                Button(item.label) { settings.maxResolution = item }
                            }
                        }
                        codecRow
                        menuRow(
                            title: "Hardware encoding",
                            value: settings.hardwareEncodingMode.label
                        ) {
                            ForEach(HardwareEncodingMode.allCases) { mode in
                                Button(mode.label) { settings.hardwareEncodingMode = mode }
                            }
                        }
                        Text(settings.hardwareEncodingMode.detail)
                            .font(Theme.sans(10))
                            .foregroundStyle(Theme.textTertiary)
                            .padding(.bottom, 11)
                        toggleRow(
                            title: "Adaptive thermal workload",
                            detail: "Lower bitrate under thermal pressure; stop accepting work only at critical thermal state.",
                            isOn: $settings.adaptiveThermalManagement
                        )
                    }

                    settingGroup("Web jobs") {
                        toggleRow(
                            title: "Web screenshots",
                            detail: "Let the PC ask this iPhone to open a page and return a PNG or JPEG screenshot. Captured with WKWebView in the foreground.",
                            isOn: $settings.allowWebShots
                        )
                        toggleRow(
                            title: "Local site server",
                            detail: "Serve an uploaded site .zip over plain LAN HTTP from JobLift and report its URL to the PC. Anyone on the same network can open it while it runs.",
                            isOn: $settings.allowSiteServe
                        )
                        toggleRow(
                            title: "Live view",
                            detail: "Open a page on this iPhone so you can browse, tap Capture for screenshots and Done to send them back as a ZIP.",
                            isOn: $settings.allowSiteView
                        )
                    }

                    Text("The PC routes jobs from the capabilities this phone reports. Every job is checked against the actual media and the runtime VideoToolbox encoders before it is accepted.")
                        .font(Theme.sans(11))
                        .foregroundStyle(Theme.textTertiary)
                        .lineSpacing(2)
                        .padding(.horizontal, 2)

                    settingGroup("Power and network") {
                        toggleRow(
                            title: "Pause on low battery",
                            detail: "Stop claiming and release active work below 20% while unplugged.",
                            isOn: $settings.pauseOnLowBattery
                        )
                        toggleRow(
                            title: "Wi-Fi only",
                            detail: "Never transfer media over cellular. Local Wi-Fi or wired networks only.",
                            isOn: $settings.wifiOnlyTransfer
                        )
                        HStack(spacing: 8) {
                            Image(systemName: environment.batterySymbol)
                                .font(.system(size: 13))
                                .foregroundStyle(Theme.textTertiary)
                            Text(environment.batteryText)
                                .font(Theme.sans(12))
                                .foregroundStyle(Theme.textPrimary)
                            Spacer()
                            Text(environment.lowPowerMode ? "Low Power Mode" : "Thermal \(environment.thermalLabel.lowercased())")
                                .font(Theme.sans(10))
                                .foregroundStyle(environment.thermalState == .critical ? Theme.danger : Theme.textTertiary)
                        }
                        .padding(.vertical, 12)
                        .overlay(alignment: .bottom) { Hairline() }
                    }

                    settingGroup("Storage") {
                        valueRow("Free space", Format.bytes(environment.freeDiskBytes))
                        valueRow("Job cache", Format.bytes(environment.workDirectoryBytes))
                        valueRow("Completed on this phone", "\(history.completedCount) jobs")
                        valueRow("Returned to the PC", Format.bytes(history.totalProcessedBytes))
                        if let clearedBytes {
                            Text("Cleared \(Format.bytes(clearedBytes)).")
                                .font(Theme.sans(11))
                                .foregroundStyle(Theme.accent)
                                .padding(.vertical, 8)
                        }
                        HStack(spacing: 10) {
                            Button("Clear job cache") { showClearAlert = true }
                                .buttonStyle(SecondaryButtonStyle())
                            Button("Clear failed history") {
                                history.clearFailedAndCanceled()
                            }
                            .buttonStyle(SecondaryButtonStyle(tint: Theme.textSecondary))
                        }
                        .padding(.vertical, 12)
                        .overlay(alignment: .bottom) { Hairline() }
                    }

                    settingGroup("Server") {
                        valueRow("Paired computer", connection.isPaired ? connection.serverName : "None")
                        if let info = connection.serverInfo {
                            valueRow("Address", connection.addressText)
                            valueRow("Version", "server \(info.version), app \(CapabilitiesService.appVersion())")
                            valueRow("Protocol", "\(info.protocolVersion)")
                            valueRow("Chunk size", Format.bytes(info.chunkSize))
                            valueRow("Lease", "\(Int(info.leaseSeconds)) s")
                        }
                        valueRow("Worker state", engine.runState.title)
                        valueRow(
                            "Background keep-alive",
                            !settings.backgroundKeepAlive ? "Off" : (engine.backgroundKeepAliveActive ? "Active" : "Inactive")
                        )
                        valueRow("Thermal state", environment.thermalLabel)
                        if connection.isPaired {
                            Button("Forget this computer") { showForgetAlert = true }
                                .buttonStyle(SecondaryButtonStyle(tint: Theme.danger))
                                .padding(.vertical, 12)
                                .overlay(alignment: .bottom) { Hairline() }
                        }
                    }

                    Text("JobLift \(CapabilitiesService.appVersion()), RenderNode protocol \(ConnectionManager.protocolVersion). The PC remains the scheduler.")
                        .font(Theme.sans(10))
                        .foregroundStyle(Theme.textTertiary)
                        .padding(.horizontal, 2)
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 30)
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .background(Theme.background)
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .toolbar(.hidden, for: .navigationBar)
            .onAppear { workerName = connection.workerName }
            .alert("Clear job cache?", isPresented: $showClearAlert) {
                Button("Cancel", role: .cancel) {}
                Button("Clear", role: .destructive) {
                    clearedBytes = environment.clearWorkDirectory()
                }
            } message: {
                Text("Removes downloaded inputs and temporary outputs. Job history and files already on the PC are untouched.")
            }
            .alert("Forget this computer?", isPresented: $showForgetAlert) {
                Button("Cancel", role: .cancel) {}
                Button("Forget", role: .destructive) {
                    connection.forgetServer()
                }
            } message: {
                Text("The worker token is removed from the Keychain.")
            }
        }
    }

    private var nameRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField("Name this iPhone", text: $workerName)
                    .font(Theme.sans(14))
                    .foregroundStyle(Theme.textPrimary)
                    .textInputAutocapitalization(.words)
                    .focused($nameFocused)
                    .submitLabel(.done)
                    .onSubmit { saveName() }
                    .onChange(of: workerName) { _, _ in nameNotice = nil }
                Button("Save") { saveName() }
                    .font(Theme.sans(12, weight: .medium))
                    .foregroundStyle(Theme.accent)
                    .buttonStyle(.plain)
            }
            if let nameNotice {
                Text(nameNotice)
                    .font(Theme.sans(10))
                    .foregroundStyle(Theme.textTertiary)
            }
        }
        .padding(.vertical, 12)
        .overlay(alignment: .bottom) { Hairline() }
    }

    private func saveName() {
        connection.updateWorkerName(workerName)
        engine.reconnectNow()
        nameFocused = false
        nameNotice = "Saved. The PC sees the new name on the next registration."
    }

    private var appearanceRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Theme")
                .font(Theme.sans(13))
                .foregroundStyle(Theme.textSecondary)
            Picker("Theme", selection: $settings.appearance) {
                ForEach(AppearanceMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            Text(appearanceDetail)
                .font(Theme.sans(10))
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 12)
        .overlay(alignment: .bottom) { Hairline() }
    }

    private var appearanceDetail: String {
        switch settings.appearance {
        case .system:
            return "Follows the iPhone's appearance setting, including scheduled Dark Mode."
        case .light:
            return "Day palette: cool paper surfaces and a deeper signal green."
        case .dark:
            return "Console palette: charcoal surfaces and the bright signal green."
        }
    }

    private var codecRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Preferred codec")
                .font(Theme.sans(13))
                .foregroundStyle(Theme.textSecondary)
            Picker("Preferred codec", selection: $settings.preferredCodec) {
                ForEach(PreferredCodec.allCases) { codec in
                    Text(codec.label).tag(codec)
                }
            }
            .pickerStyle(.segmented)
            Text("Used when the PC has a choice of worker; each job's own spec still decides the output codec.")
                .font(Theme.sans(10))
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 12)
        .overlay(alignment: .bottom) { Hairline() }
    }

    private func settingGroup<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel(text: title)
            VStack(spacing: 0) {
                Hairline()
                content()
            }
        }
    }

    private func toggleRow(title: String, detail: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Theme.sans(13, weight: .medium))
                    .foregroundStyle(Theme.textPrimary)
                Text(detail)
                    .font(Theme.sans(11))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .tint(Theme.accent)
        .padding(.vertical, 12)
        .overlay(alignment: .bottom) { Hairline() }
    }

    private func menuRow<Content: View>(
        title: String,
        value: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack {
            Text(title)
                .font(Theme.sans(13))
                .foregroundStyle(Theme.textSecondary)
            Spacer()
            Menu {
                content()
            } label: {
                HStack(spacing: 5) {
                    Text(value)
                        .font(Theme.sans(12, weight: .medium))
                        .foregroundStyle(Theme.textPrimary)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(Theme.textTertiary)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(Theme.surfaceRaised)
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(Theme.border, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
        }
        .padding(.vertical, 12)
        .overlay(alignment: .bottom) { Hairline() }
    }

    private func valueRow(_ key: String, _ value: String) -> some View {
        KeyValueRow(key: key, value: value)
            .padding(.vertical, 11)
            .overlay(alignment: .bottom) { Hairline() }
    }
}
