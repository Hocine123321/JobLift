import SwiftUI

struct DashboardView: View {
    @EnvironmentObject private var engine: WorkerEngine
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var environment: EnvironmentMonitor
    @EnvironmentObject private var history: JobHistoryStore
    @Binding var selectedTab: AppTab

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    masthead
                    enginePanel
                    if let error = engine.lastError {
                        errorBanner(error)
                    }
                    systemSection
                    lifetimeRow
                    recentSection
                    footer
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 28)
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .background(Theme.background)
            .scrollIndicators(.hidden)
            .toolbar(.hidden, for: .navigationBar)
            .refreshable {
                environment.refresh()
                await engine.refreshJobs()
            }
        }
    }

    // MARK: - Masthead

    private var masthead: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 7) {
                Text("JobLift")
                    .font(Theme.sans(15, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                Circle()
                    .fill(Theme.accent)
                    .frame(width: 4, height: 4)
                Text("Render node")
                    .font(Theme.sans(11))
                    .foregroundStyle(Theme.textTertiary)
                Spacer()
                LiveDot(active: engine.isConnected || engine.currentJob != nil, color: engine.isConnected ? Theme.accent : Theme.textTertiary)
                Text(connection.phase.title)
                    .font(Theme.sans(11, weight: .medium))
                    .foregroundStyle(engine.isConnected ? Theme.accent : Theme.textSecondary)
            }

            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(connection.serverName.isEmpty ? "No computer connected" : connection.serverName)
                        .font(Theme.display(28))
                        .tracking(-0.7)
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(2)
                    Text(connection.isPaired ? connection.addressText : "Pair a PC to turn this iPhone into an encoding worker.")
                        .font(connection.isPaired ? Theme.mono(10) : Theme.sans(12))
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(2)
                }
                Spacer(minLength: 4)
                StatusPill(text: engine.runState.title, color: stateColor)
            }
        }
    }

    private var stateColor: Color {
        switch engine.runState {
        case .disconnected: return Theme.textTertiary
        case .idle: return Theme.accent
        case .receiving, .processing, .uploading: return Theme.info
        case .paused: return Theme.warning
        case .thermalThrottling: return Theme.danger
        }
    }

    // MARK: - Engine panel

    @ViewBuilder
    private var enginePanel: some View {
        if let job = engine.currentJob {
            PrimaryPanel {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(alignment: .center, spacing: 10) {
                        LiveDot(active: true, color: Theme.info)
                        Text(engine.currentStageLabel)
                            .font(Theme.sans(12, weight: .medium))
                            .foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Text(String(job.id.prefix(8)))
                            .font(Theme.mono(10))
                            .foregroundStyle(Theme.textTertiary)
                    }

                    Text(job.output.name)
                        .font(Theme.sans(19, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(2)

                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        if let kind = job.webKind {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(kind.title)
                                    .font(Theme.sans(17, weight: .medium))
                                    .foregroundStyle(Theme.textPrimary)
                                Text(kind.statusLine(
                                    stage: engine.progress?.stage ?? "loading",
                                    servedUrl: engine.progress?.servedUrl
                                ))
                                .font(Theme.mono(10))
                                .foregroundStyle(Theme.textTertiary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            }
                        } else {
                            TimecodeDisplay(
                                elapsed: engine.progress?.encodedSeconds,
                                total: engine.progress?.totalSeconds
                            )
                        }
                        Spacer(minLength: 6)
                        Text(Format.percent(engine.progress?.overall ?? 0))
                            .font(Theme.mono(20, weight: .medium))
                            .foregroundStyle(Theme.accent)
                            .monospacedDigit()
                            .contentTransition(.numericText())
                    }

                    StageRail(stage: engine.progress?.stage ?? "downloading", jobType: job.jobType)

                    if job.isWebJob {
                        HStack(alignment: .firstTextBaseline, spacing: 0) {
                            inlineMetric("Kind", job.webKind?.shortTitle ?? "Web")
                            verticalRule
                            inlineMetric("Output", job.output.name)
                            verticalRule
                            inlineMetric("Stage", engine.currentStageLabel)
                        }
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 0) {
                            inlineMetric("Speed", Format.speed(engine.progress?.speed))
                            verticalRule
                            inlineMetric("Remaining", Format.eta(engine.progress?.etaSeconds))
                            verticalRule
                            inlineMetric("Input", Format.bytes(job.input.sizeBytes))
                        }
                    }

                    HStack(spacing: 8) {
                        if let kind = job.webKind {
                            CodecTag(text: kind.shortTitle)
                            CodecTag(text: job.outputKindValue.uppercased())
                        } else {
                            CodecTag(text: job.codec.uppercased())
                            CodecTag(text: job.resolution)
                            if let quality = job.quality {
                                CodecTag(text: quality.capitalized)
                            } else if let bitrate = job.videoBitrateKbps {
                                CodecTag(text: "\(bitrate) kbps")
                            }
                        }
                        Spacer(minLength: 4)
                        Button {
                            engine.cancelCurrentJob()
                        } label: {
                            Label("Cancel", systemImage: "xmark.circle")
                                .labelStyle(.titleAndIcon)
                        }
                        .font(Theme.sans(12, weight: .medium))
                        .foregroundStyle(Theme.danger)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(minHeight: 34)
                        .background(Theme.surfaceRaised)
                        .overlay(
                            Capsule().stroke(Theme.border, lineWidth: 1)
                        )
                        .clipShape(Capsule())
                        .buttonStyle(.plain)
                    }
                }
            }
        } else {
            PrimaryPanel {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(alignment: .center, spacing: 10) {
                        LiveDot(active: engine.canAcceptJobs, color: engine.canAcceptJobs ? Theme.accent : Theme.warning)
                        Text(engine.availabilityLabel)
                            .font(Theme.sans(14, weight: .medium))
                            .foregroundStyle(Theme.textPrimary)
                        Spacer()
                        if connection.isPaired {
                            Toggle(
                                "",
                                isOn: Binding(
                                    get: { !engine.manualPause },
                                    set: { engine.setManualPause(!$0) }
                                )
                            )
                            .labelsHidden()
                            .tint(Theme.accent)
                            .accessibilityLabel("Accept jobs")
                        }
                    }

                    Text(engine.canAcceptJobs ? "Waiting for the PC to lease the next job." : pausedExplanation)
                        .font(Theme.sans(13))
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .lineSpacing(2)

                    if !connection.isPaired {
                        Button {
                            selectedTab = .connection
                        } label: {
                            Label("Pair a computer", systemImage: "link")
                        }
                        .buttonStyle(PrimaryButtonStyle())
                    } else {
                        HStack(spacing: 12) {
                            Label("VideoToolbox", systemImage: "cpu")
                            Label("Resumable transfers", systemImage: "arrow.up.arrow.down")
                        }
                        .font(Theme.sans(11))
                        .foregroundStyle(Theme.textTertiary)
                        .labelStyle(.titleAndIcon)

                        if !engine.isConnected {
                            Button {
                                engine.reconnectNow()
                            } label: {
                                Label("Reconnect to PC", systemImage: "arrow.clockwise")
                            }
                            .buttonStyle(SecondaryButtonStyle())
                        }
                    }

                    if let heartbeat = engine.lastHeartbeat {
                        TimelineView(.periodic(from: .now, by: 30)) { _ in
                            Text("Last contact \(Format.relative(ISO8601DateFormatter().string(from: heartbeat)))")
                                .font(Theme.sans(10))
                                .foregroundStyle(Theme.textTertiary)
                        }
                    }
                }
            }
        }
    }

    private var pausedExplanation: String {
        if !connection.isPaired { return "Connect to the PC running RenderNode first." }
        if !settings.autoAcceptJobs { return "Automatic job acceptance is off in Settings." }
        if environment.thermalState == .critical || environment.thermalState == .serious {
            return "The iPhone is under thermal pressure. The PC keeps the job until the phone cools."
        }
        if settings.isBatteryLow(battery: environment.batteryLevel, charging: environment.isCharging) {
            return "Battery is low and the phone is unplugged. Connect power to resume."
        }
        if settings.wifiOnlyTransfer && !environment.isOnWiFi {
            return "Wi-Fi only is on and the phone is not on Wi-Fi."
        }
        if environment.lowPowerMode { return "Low Power Mode pauses new work to protect battery life." }
        return "This worker is paused. Turn the switch on to accept jobs."
    }

    private func inlineMetric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(Theme.sans(10))
                .foregroundStyle(Theme.textTertiary)
            Text(value)
                .font(Theme.mono(12, weight: .medium))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var verticalRule: some View {
        Rectangle()
            .fill(Theme.border)
            .frame(width: 1, height: 26)
            .padding(.horizontal, 12)
    }

    // MARK: - Device

    private var systemSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(text: "This device", trailing: environment.networkLabel)
            SystemStrip(readings: [
                SystemReading(
                    label: "Thermal",
                    value: environment.thermalLabel,
                    detail: "iOS thermal state",
                    symbol: environment.thermalSymbol,
                    tint: environment.thermalState == .critical || environment.thermalState == .serious ? Theme.danger : Theme.textPrimary
                ),
                SystemReading(
                    label: "Battery",
                    value: environment.batteryText,
                    detail: environment.lowPowerMode ? "Low Power Mode" : "Power",
                    symbol: environment.batterySymbol,
                    tint: settings.isBatteryLow(battery: environment.batteryLevel, charging: environment.isCharging) ? Theme.warning : Theme.textPrimary
                ),
                SystemReading(
                    label: "Storage",
                    value: Format.bytes(environment.freeDiskBytes),
                    detail: "\(Format.bytes(environment.workDirectoryBytes)) cache",
                    symbol: "internaldrive",
                    tint: environment.freeDiskBytes > 0 && environment.freeDiskBytes < AppSettings.minimumFreeStorageBytes ? Theme.warning : Theme.textPrimary
                ),
            ])
        }
    }

    private var lifetimeRow: some View {
        HStack(alignment: .top, spacing: 0) {
            lifetimeMetric("Completed", "\(history.completedCount)", tint: Theme.accent)
            verticalRule
            lifetimeMetric("Returned", Format.bytes(history.totalProcessedBytes), tint: Theme.textPrimary)
            verticalRule
            lifetimeMetric("Failed", "\(history.failedCount)", tint: history.failedCount > 0 ? Theme.danger : Theme.textPrimary)
        }
        .padding(.top, 1)
    }

    private func lifetimeMetric(_ label: String, _ value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(Theme.sans(10))
                .foregroundStyle(Theme.textTertiary)
            Text(value)
                .font(Theme.mono(14, weight: .medium))
                .foregroundStyle(tint)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Recent

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SectionLabel(text: "Recent output", trailing: history.records.isEmpty ? nil : "\(history.records.count) jobs")
                Button {
                    selectedTab = .jobs
                } label: {
                    Text("All jobs")
                        .font(Theme.sans(11, weight: .medium))
                        .foregroundStyle(Theme.textSecondary)
                }
                .buttonStyle(.plain)
            }

            if history.records.isEmpty {
                EmptyState(
                    symbol: "tray",
                    title: "No finished jobs yet",
                    message: "Verified encodes will appear here with their output size and result."
                )
            } else {
                VStack(spacing: 0) {
                    Hairline()
                    ForEach(Array(history.records.prefix(4))) { record in
                        HStack(alignment: .center, spacing: 10) {
                            Circle()
                                .fill(record.isSuccess ? Theme.accent : Theme.danger)
                                .frame(width: 5, height: 5)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(record.name)
                                    .font(Theme.sans(13))
                                    .foregroundStyle(Theme.textPrimary)
                                    .lineLimit(1)
                                HStack(spacing: 6) {
                                    Text(record.kindLabel)
                                        .font(Theme.mono(10))
                                    if !record.isWebJob {
                                        Text(record.resolution)
                                            .font(Theme.sans(10))
                                    }
                                    Text(record.stateLabel)
                                        .font(Theme.sans(10))
                                }
                                .foregroundStyle(Theme.textTertiary)
                            }
                            Spacer(minLength: 8)
                            Text(Format.relative(ISO8601DateFormatter().string(from: record.finishedAt)))
                                .font(Theme.sans(10))
                                .foregroundStyle(Theme.textTertiary)
                        }
                        .padding(.vertical, 11)
                        Hairline()
                    }
                }
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("The PC schedules work. This iPhone only executes the lease it holds.")
                .font(Theme.sans(10))
                .foregroundStyle(Theme.textTertiary)
            if let info = connection.serverInfo {
                Text("Server \(info.version), protocol \(info.protocolVersion), lease \(Int(info.leaseSeconds))s")
                    .font(Theme.sans(10))
                    .foregroundStyle(Theme.textTertiary)
            }
        }
        .padding(.top, 2)
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.danger)
            Text(message)
                .font(Theme.sans(12))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.danger.opacity(0.07))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.cornerSmall, style: .continuous)
                .stroke(Theme.danger.opacity(0.22), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: Theme.cornerSmall, style: .continuous))
    }
}
