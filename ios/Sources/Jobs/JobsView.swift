import SwiftUI

struct JobsView: View {
    @EnvironmentObject private var engine: WorkerEngine
    @EnvironmentObject private var history: JobHistoryStore
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var settings: AppSettings

    private enum Filter: String, CaseIterable, Identifiable {
        case all = "All"
        case active = "Active"
        case waiting = "Waiting"
        case completed = "Done"
        case failed = "Failed"
        var id: String { rawValue }
    }

    @State private var filter: Filter = .all
    @State private var selectedJob: JobSummary?
    @State private var refreshing = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    PageHeader(title: "Jobs", subtitle: "Queued on the PC, running here, and results from this phone.") {
                        Button {
                            Task { await refresh() }
                        } label: {
                            Group {
                                if refreshing {
                                    ProgressView()
                                        .controlSize(.mini)
                                        .tint(Theme.textSecondary)
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundStyle(Theme.textSecondary)
                                }
                            }
                            .frame(width: 44, height: 44)
                            .background(Theme.surface)
                            .overlay(Circle().stroke(Theme.border, lineWidth: 1))
                            .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .disabled(refreshing || !connection.isPaired)
                        .accessibilityLabel("Refresh jobs")
                    }

                    summaryLine
                    currentJob
                    filterPicker
                    content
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
            .refreshable { await refresh() }
            .sheet(item: $selectedJob) { job in
                JobDetailView(job: job)
                    .environmentObject(engine)
                    .environmentObject(connection)
                    .preferredColorScheme(settings.appearance.colorScheme)
                    .presentationDragIndicator(.visible)
                    .presentationBackground(Theme.background)
            }
        }
    }

    private var summaryLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            summaryItem("\(engine.queuedJobs.count)", "waiting", tint: Theme.warning)
            summaryDivider
            summaryItem("\(history.completedCount)", "completed", tint: Theme.accent)
            summaryDivider
            summaryItem("\(history.failedCount)", "failed or interrupted", tint: history.failedCount > 0 ? Theme.danger : Theme.textPrimary)
        }
    }

    private func summaryItem(_ value: String, _ label: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value)
                .font(Theme.mono(19, weight: .medium))
                .foregroundStyle(tint)
                .contentTransition(.numericText())
            Text(label)
                .font(Theme.sans(10))
                .foregroundStyle(Theme.textTertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var summaryDivider: some View {
        Rectangle()
            .fill(Theme.border)
            .frame(width: 1, height: 28)
            .padding(.horizontal, 12)
    }

    @ViewBuilder
    private var currentJob: some View {
        if let job = engine.currentJob {
            SurfaceCard(padding: 18, radius: Theme.cornerLarge, borderColor: Theme.borderStrong) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 8) {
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
                        .font(Theme.sans(17, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(2)
                    HStack(alignment: .firstTextBaseline) {
                        if let kind = job.webKind {
                            Text(kind.statusLine(
                                stage: engine.progress?.stage ?? "loading",
                                servedUrl: engine.progress?.servedUrl
                            ))
                            .font(Theme.mono(12, weight: .medium))
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        } else {
                            TimecodeDisplay(
                                elapsed: engine.progress?.encodedSeconds,
                                total: engine.progress?.totalSeconds,
                                compact: true
                            )
                        }
                        Spacer()
                        Text(Format.percent(engine.progress?.overall ?? 0))
                            .font(Theme.mono(15, weight: .medium))
                            .foregroundStyle(Theme.accent)
                    }
                    StageRail(stage: engine.progress?.stage ?? "downloading", jobType: job.jobType, compact: true)
                    HStack {
                        if job.isWebJob {
                            Text("\(job.webKind?.title ?? "Web job") · \(job.outputKindValue.uppercased())")
                                .font(Theme.sans(11))
                                .foregroundStyle(Theme.textTertiary)
                        } else {
                            Text("\(Format.speed(engine.progress?.speed)) speed, \(Format.eta(engine.progress?.etaSeconds)) left")
                                .font(Theme.sans(11))
                                .foregroundStyle(Theme.textTertiary)
                        }
                        Spacer()
                        Button("Cancel job") { engine.cancelCurrentJob() }
                            .font(Theme.sans(12, weight: .medium))
                            .foregroundStyle(Theme.danger)
                            .buttonStyle(.plain)
                    }
                }
            }
        } else {
            SurfaceCard(padding: 16, radius: Theme.cornerMedium) {
                HStack(spacing: 10) {
                    LiveDot(active: engine.acceptingJobs, color: engine.acceptingJobs ? Theme.accent : Theme.warning)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(engine.acceptingJobs ? "Worker idle" : "Worker paused")
                            .font(Theme.sans(13, weight: .medium))
                            .foregroundStyle(Theme.textPrimary)
                        Text(engine.availabilityLabel)
                            .font(Theme.sans(11))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    Spacer()
                }
            }
        }
    }

    private var filterPicker: some View {
        Picker("Filter", selection: $filter) {
            ForEach(Filter.allCases) { item in
                Text(item.rawValue).tag(item)
            }
        }
        .pickerStyle(.segmented)
    }

    @ViewBuilder
    private var content: some View {
        let otherActive = engine.activeJobs.filter { $0.id != engine.currentJob?.id }
        let waiting = engine.queuedJobs
        let serverTerminal = engine.terminalJobs
        let historyOnly = history.records.filter { record in
            !engine.jobs.contains(where: { $0.id == record.jobId })
        }
        let matchingServer = serverTerminal.filter { matchesTerminal($0.state) }
        let matchingHistory = historyOnly.filter { matchesTerminal($0.state) }

        VStack(alignment: .leading, spacing: 20) {
            if filter == .active, otherActive.isEmpty {
                EmptyState(
                    symbol: "dot.radiowaves.left.and.right",
                    title: "Nothing is encoding",
                    message: "A job claimed by this iPhone appears here while it is receiving, encoding, or uploading."
                )
            }
            if (filter == .all || filter == .active), !otherActive.isEmpty {
                listSection("Active elsewhere") {
                    ForEach(otherActive) { job in
                        jobRow(job)
                    }
                }
            }
            if filter == .all || filter == .waiting {
                listSection("Waiting on the PC") {
                    if waiting.isEmpty {
                        EmptyState(
                            symbol: "clock",
                            title: "Nothing is queued",
                            message: "Jobs submitted by the agent appear here before the phone claims them."
                        )
                    } else {
                        ForEach(waiting) { job in
                            jobRow(job)
                        }
                    }
                }
            }
            if filter == .all || filter == .completed || filter == .failed {
                listSection("Results") {
                    if serverTerminal.isEmpty && historyOnly.isEmpty {
                        EmptyState(
                            symbol: "tray",
                            title: "No history yet",
                            message: "Completed and failed jobs appear here after the first run."
                        )
                    } else if matchingServer.isEmpty && matchingHistory.isEmpty {
                        EmptyState(
                            symbol: "line.3.horizontal.decrease.circle",
                            title: filter == .completed ? "No completed jobs" : "No failed jobs",
                            message: "Switch to All to see every finished job."
                        )
                    } else {
                        ForEach(matchingServer) { job in
                            jobRow(job)
                        }
                        ForEach(matchingHistory) { record in
                            historyRow(record)
                        }
                    }
                }
            }
        }
    }

    private func matchesTerminal(_ state: String) -> Bool {
        switch filter {
        case .completed: return state == "completed"
        case .failed: return state == "failed" || state == "canceled" || state == "interrupted"
        case .all, .active, .waiting: return true
        }
    }

    private func listSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionLabel(text: title)
                .padding(.bottom, 6)
            Hairline()
            content()
        }
    }

    private func jobRow(_ job: JobSummary) -> some View {
        Button {
            selectedJob = job
        } label: {
            HStack(alignment: .center, spacing: 12) {
                Circle()
                    .fill(stateColor(job.state))
                    .frame(width: 6, height: 6)
                VStack(alignment: .leading, spacing: 3) {
                    Text(job.displayName)
                        .font(Theme.sans(13, weight: .medium))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    HStack(spacing: 7) {
                        Text(String(job.id.prefix(8)))
                            .font(Theme.mono(10))
                            .foregroundStyle(Theme.textTertiary)
                        Text(job.stageLabel)
                            .font(Theme.sans(10))
                            .foregroundStyle(Theme.textSecondary)
                        if let kind = job.webKind {
                            Text(kind.shortTitle)
                                .font(Theme.sans(10))
                                .foregroundStyle(Theme.textTertiary)
                        } else if let codec = job.codec {
                            Text(codec.uppercased())
                                .font(Theme.mono(10))
                                .foregroundStyle(Theme.textTertiary)
                        }
                    }
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 3) {
                    Text(job.stateLabel)
                        .font(Theme.sans(10, weight: .medium))
                        .foregroundStyle(stateColor(job.state))
                    if job.isActive || job.state == "queued" {
                        Text(Format.percent(job.overallFraction))
                            .font(Theme.mono(10))
                            .foregroundStyle(Theme.textTertiary)
                    } else if let bytes = job.output?.sizeBytes {
                        Text(Format.bytes(bytes))
                            .font(Theme.mono(10))
                            .foregroundStyle(Theme.textTertiary)
                    }
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.textTertiary)
            }
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .bottom) { Hairline() }
    }

    private func historyRow(_ record: JobHistoryRecord) -> some View {
        HStack(spacing: 12) {
            Circle()
                .fill(record.isSuccess ? Theme.accent : Theme.danger)
                .frame(width: 6, height: 6)
            VStack(alignment: .leading, spacing: 3) {
                Text(record.name)
                    .font(Theme.sans(13, weight: .medium))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                HStack(spacing: 7) {
                    Text(String(record.jobId.prefix(8)))
                        .font(Theme.mono(10))
                        .foregroundStyle(Theme.textTertiary)
                    Text(record.kindLabel)
                        .font(Theme.mono(10))
                        .foregroundStyle(Theme.textTertiary)
                    if !record.isWebJob {
                        Text(record.resolution)
                            .font(Theme.sans(10))
                            .foregroundStyle(Theme.textTertiary)
                    }
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 3) {
                Text(record.stateLabel)
                    .font(Theme.sans(10, weight: .medium))
                    .foregroundStyle(record.isSuccess ? Theme.accent : Theme.danger)
                Text(Format.relative(ISO8601DateFormatter().string(from: record.finishedAt)))
                    .font(Theme.sans(10))
                    .foregroundStyle(Theme.textTertiary)
            }
        }
        .padding(.vertical, 12)
        .overlay(alignment: .bottom) { Hairline() }
    }

    private func stateColor(_ state: String) -> Color {
        switch state {
        case "completed": return Theme.accent
        case "failed", "canceled", "interrupted": return Theme.danger
        case "processing", "uploading", "claimed": return Theme.info
        case "queued": return Theme.warning
        default: return Theme.textTertiary
        }
    }

    private func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        await engine.refreshJobs()
        refreshing = false
    }
}

// MARK: - Detail

struct JobDetailView: View {
    let job: JobSummary
    @EnvironmentObject private var engine: WorkerEngine
    @EnvironmentObject private var connection: ConnectionManager
    @Environment(\.dismiss) private var dismiss
    @State private var working = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    statusHeader
                    specSection
                    transferSection
                    errorSection
                    controls
                }
                .padding(20)
            }
            .background(Theme.background)
            .navigationTitle("Job details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(Theme.accent)
                }
            }
        }
    }

    private var statusHeader: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                StatusPill(text: job.stateLabel, color: stateColor)
                Spacer()
                Text(job.stageLabel)
                    .font(Theme.sans(11))
                    .foregroundStyle(Theme.textSecondary)
            }
            Text(job.displayName)
                .font(Theme.display(23))
                .tracking(-0.3)
                .foregroundStyle(Theme.textPrimary)
            if job.isActive || job.state == "queued" {
                if let kind = job.webKind {
                    Text(kind.statusLine(stage: job.stage ?? "", servedUrl: job.servedUrl))
                        .font(Theme.mono(11, weight: .medium))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                } else {
                    TimecodeDisplay(elapsed: job.encodedSeconds, total: job.totalSeconds, compact: true)
                }
                ThinProgressBar(value: job.overallFraction)
                HStack {
                    Text(Format.percent(job.overallFraction))
                        .font(Theme.mono(11, weight: .medium))
                        .foregroundStyle(Theme.textPrimary)
                    Spacer()
                    if job.isWebJob {
                        Text(job.webKind?.title ?? "Web job")
                            .font(Theme.sans(10))
                            .foregroundStyle(Theme.textSecondary)
                    } else {
                        Text("\(Format.speed(job.speed)), \(Format.eta(job.etaSeconds)) left")
                            .font(Theme.sans(10))
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
            }
        }
    }

    private var specSection: some View {
        detailSection("Specification") {
            KeyValueRow(key: "Job ID", value: job.id)
            if let kind = job.webKind {
                KeyValueRow(key: "Kind", value: kind.title)
                KeyValueRow(key: "Output kind", value: job.outputKindValue.uppercased())
                webSpecRows
                if let served = job.servedUrl, !served.isEmpty {
                    KeyValueRow(key: "Served URL", value: served)
                }
            } else {
                KeyValueRow(key: "Codec", value: (job.codec ?? "—").uppercased())
                KeyValueRow(key: "Resolution", value: job.resolution ?? "—")
                KeyValueRow(key: "Frame rate", value: fpsText)
                KeyValueRow(key: "Quality", value: job.quality?.capitalized ?? "—")
                KeyValueRow(key: "Video bitrate", value: job.videoBitrateKbps.map { "\($0) kbps" } ?? "—")
                KeyValueRow(key: "Audio", value: audioText)
            }
            KeyValueRow(key: "Priority", value: "\(job.priority ?? 0)")
            KeyValueRow(key: "Attempts", value: "\(job.attempts ?? 0) of \(job.maxAttempts ?? 0)")
            if let metadata = metadataText {
                Hairline()
                Text(metadata)
                    .font(Theme.mono(10))
                    .foregroundStyle(Theme.textSecondary)
                    .textSelection(.enabled)
            }
        }
    }

    @ViewBuilder
    private var webSpecRows: some View {
        if let spec = job.spec {
            if let url = spec["url"]?.stringValue {
                KeyValueRow(key: "URL", value: url)
            }
            if let width = spec["width"]?.numberValue, let height = spec["height"]?.numberValue {
                let scale = spec["scale"]?.numberValue ?? 1
                KeyValueRow(
                    key: "Viewport",
                    value: String(format: "%.0f×%.0f @%gx", width, height, scale)
                )
            }
            if let format = spec["format"]?.stringValue {
                KeyValueRow(key: "Format", value: format.uppercased())
            }
            if let quality = spec["quality"]?.numberValue {
                KeyValueRow(key: "Quality", value: "\(Int(quality))")
            }
            if let wait = spec["wait_ms"]?.numberValue {
                KeyValueRow(key: "Wait", value: "\(Int(wait)) ms")
            }
            if let full = spec["full_page"]?.boolValue {
                KeyValueRow(key: "Full page", value: full ? "Yes" : "No")
            }
            if let seconds = spec["serve_seconds"]?.numberValue {
                KeyValueRow(key: "Serve for", value: "\(Int(seconds)) s")
            }
            if let port = spec["port"]?.numberValue {
                KeyValueRow(key: "Port", value: Int(port) == 0 ? "Automatic" : "\(Int(port))")
            }
            if let index = spec["index"]?.stringValue {
                KeyValueRow(key: "Index", value: index)
            }
        }
    }

    private var transferSection: some View {
        detailSection("Transfer") {
            KeyValueRow(key: "Input", value: job.input?.name ?? "—")
            if let size = job.input?.sizeBytes, size > 0 {
                KeyValueRow(key: "Input size", value: Format.bytes(size))
                KeyValueRow(key: "Input SHA-256", value: shortHash(job.input?.sha256))
            }
            KeyValueRow(key: "Output", value: job.output?.name ?? "—")
            KeyValueRow(key: "Output size", value: Format.bytes(job.output?.sizeBytes))
            KeyValueRow(key: "Output SHA-256", value: shortHash(job.output?.sha256))
            KeyValueRow(key: "Created", value: Format.relative(job.createdAt))
            KeyValueRow(key: "Updated", value: Format.relative(job.updatedAt))
        }
    }

    @ViewBuilder
    private var errorSection: some View {
        if let error = job.error {
            detailSection("Failure") {
                Text(error.code)
                    .font(Theme.mono(12, weight: .medium))
                    .foregroundStyle(Theme.danger)
                Text(error.message)
                    .font(Theme.sans(12))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func detailSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(text: title)
            VStack(alignment: .leading, spacing: 10) {
                content()
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface)
            .overlay(
                RoundedRectangle(cornerRadius: Theme.cornerMedium, style: .continuous)
                    .stroke(Theme.border, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: Theme.cornerMedium, style: .continuous))
        }
    }

    @ViewBuilder
    private var controls: some View {
        VStack(spacing: 9) {
            if job.isActive || job.state == "queued" {
                Button {
                    working = true
                    Task {
                        await engine.cancelJob(jobId: job.id)
                        working = false
                        dismiss()
                    }
                } label: {
                    Label("Cancel job", systemImage: "xmark.circle")
                }
                .buttonStyle(SecondaryButtonStyle(tint: Theme.danger))
                .disabled(working || !connection.isPaired)
            }
            if job.isTerminal {
                Button {
                    working = true
                    Task {
                        await engine.retryJob(jobId: job.id)
                        working = false
                        dismiss()
                    }
                } label: {
                    Label("Retry on this iPhone", systemImage: "arrow.clockwise")
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(working || !connection.isPaired)
            }
        }
    }

    private var stateColor: Color {
        switch job.state {
        case "completed": return Theme.accent
        case "failed", "canceled", "interrupted": return Theme.danger
        case "processing", "uploading", "claimed": return Theme.info
        case "queued": return Theme.warning
        default: return Theme.textTertiary
        }
    }

    private var fpsText: String {
        guard let fps = job.fps else { return "Source" }
        switch fps {
        case .number(let value):
            return value.rounded() == value ? "\(Int(value)) fps" : String(format: "%.2f fps", value)
        case .string(let value):
            return value == "source" ? "Source" : value
        default:
            return "Source"
        }
    }

    private var audioText: String {
        guard let audio = job.audio else { return "—" }
        switch audio.mode {
        case .none: return "No audio"
        case .copy: return "Stream copy"
        case .aac: return "AAC \(audio.bitrateKbps ?? 0) kbps"
        }
    }

    private var metadataText: String? {
        guard let metadata = job.metadata, !metadata.isEmpty,
              let data = try? JSONEncoder().encode(metadata) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func shortHash(_ value: String?) -> String {
        guard let value, value.count > 16 else { return value ?? "—" }
        return "\(value.prefix(10))…\(value.suffix(6))"
    }
}
