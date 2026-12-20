import ActivityKit
import SwiftUI
import WidgetKit

@main
struct JobLiftWidgetBundle: WidgetBundle {
    var body: some Widget {
        JobActivityWidget()
    }
}

/// Lock Screen and Dynamic Island presentation of the job this iPhone is
/// running. Every value comes from the activity's content state, which the app
/// fills from the worker's real stage and progress snapshots.
struct JobActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: JobActivityAttributes.self) { context in
            LockScreenJobView(attributes: context.attributes, state: context.state)
                .activityBackgroundTint(LiveTheme.background)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    ExpandedLeading(attributes: context.attributes, state: context.state)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    ExpandedTrailing(attributes: context.attributes, state: context.state)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    ExpandedBottom(attributes: context.attributes, state: context.state)
                }
            } compactLeading: {
                Image(systemName: iconName(for: context.state.phase))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(phaseTint(for: context.state.phase))
            } compactTrailing: {
                Text(compactText(for: context.state))
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(phaseTint(for: context.state.phase))
                    .lineLimit(1)
            } minimal: {
                Image(systemName: iconName(for: context.state.phase))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(phaseTint(for: context.state.phase))
            }
            .keylineTint(LiveTheme.accent)
        }
    }
}

// MARK: - Lock Screen

private struct LockScreenJobView: View {
    let attributes: JobActivityAttributes
    let state: JobActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                Circle()
                    .fill(phaseTint(for: state.phase))
                    .frame(width: 6, height: 6)
                Text("JobLift")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(LiveTheme.textPrimary)
                Spacer(minLength: 6)
                Text(state.phase.label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(phaseTint(for: state.phase))
                    .lineLimit(1)
            }

            Text(attributes.fileName)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(LiveTheme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)

            if state.isActive {
                activeBody
            } else {
                terminalBody
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var activeBody: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if attributes.isWebJob {
                    Text(attributes.kindTitle)
                        .font(.system(size: 15, weight: .medium, design: .monospaced))
                        .foregroundStyle(LiveTheme.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Text(state.phase.label)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(LiveTheme.textTertiary)
                        .lineLimit(1)
                } else {
                    Text(JobActivityFormat.timecode(state.encodedSeconds))
                        .font(.system(size: 24, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(LiveTheme.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Text("of \(JobActivityFormat.timecode(state.totalSeconds))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(LiveTheme.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(JobActivityFormat.percent(state.overall))
                    .font(.system(size: 19, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(LiveTheme.accent)
            }

            StageRailView(phase: state.phase, jobType: attributes.jobType)

            HStack(spacing: 8) {
                if attributes.isWebJob {
                    Text(state.phase.label)
                    Spacer(minLength: 4)
                    Text(attributes.detailLine)
                        .foregroundStyle(LiveTheme.textTertiary)
                } else {
                    Text(JobActivityFormat.speed(state.speed))
                    Text("·")
                    Text("\(JobActivityFormat.eta(state.etaSeconds)) left")
                    Spacer(minLength: 4)
                    Text(attributes.detailLine)
                        .foregroundStyle(LiveTheme.textTertiary)
                }
            }
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(LiveTheme.textSecondary)
            .lineLimit(1)

            if let note = state.note {
                Text(note)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(LiveTheme.warning)
                    .lineLimit(1)
            }
        }
    }

    private var terminalBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if attributes.isWebJob {
                    Text(attributes.kindTitle)
                        .font(.system(size: 18, weight: .medium, design: .monospaced))
                        .foregroundStyle(LiveTheme.textPrimary)
                        .lineLimit(1)
                } else {
                    Text(JobActivityFormat.timecode(state.encodedSeconds))
                        .font(.system(size: 22, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(LiveTheme.textPrimary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(attributes.detailLine)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(LiveTheme.textTertiary)
            }
            if let note = state.note {
                Text(note)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(phaseTint(for: state.phase))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - Dynamic Island

private struct ExpandedLeading: View {
    let attributes: JobActivityAttributes
    let state: JobActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(state.phase.label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(phaseTint(for: state.phase))
                .lineLimit(1)
            Text(attributes.fileName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(LiveTheme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ExpandedTrailing: View {
    let attributes: JobActivityAttributes
    let state: JobActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .trailing, spacing: 2) {
            if state.isActive {
                Text(JobActivityFormat.percent(state.overall))
                    .font(.system(size: 15, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(LiveTheme.accent)
                if attributes.isWebJob {
                    Text(state.phase.label)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(LiveTheme.textTertiary)
                } else {
                    Text(JobActivityFormat.timecode(state.encodedSeconds))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(LiveTheme.textTertiary)
                }
            } else if attributes.isWebJob {
                Text(state.phase.label)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(phaseTint(for: state.phase))
            } else {
                Text(JobActivityFormat.timecode(state.encodedSeconds))
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(phaseTint(for: state.phase))
            }
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

private struct ExpandedBottom: View {
    let attributes: JobActivityAttributes
    let state: JobActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if state.isActive {
                StageRailView(phase: state.phase, jobType: attributes.jobType)
                HStack(spacing: 6) {
                    if attributes.isWebJob {
                        Text(state.phase.label)
                    } else {
                        Text(JobActivityFormat.speed(state.speed))
                        Text("·")
                        Text("\(JobActivityFormat.eta(state.etaSeconds)) left")
                    }
                    Spacer(minLength: 4)
                    if let note = state.note {
                        Text(note)
                            .foregroundStyle(LiveTheme.warning)
                    }
                }
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(LiveTheme.textSecondary)
                .lineLimit(1)
            } else {
                HStack(spacing: 6) {
                    Text(state.note ?? attributes.detailLine)
                        .foregroundStyle(phaseTint(for: state.phase))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(attributes.detailLine)
                        .foregroundStyle(LiveTheme.textTertiary)
                        .lineLimit(1)
                }
                .font(.system(size: 10, weight: .medium, design: .monospaced))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Shared pieces

private struct StageRailView: View {
    let phase: JobActivityAttributes.ContentState.Phase
    let jobType: String?

    private var isWeb: Bool {
        jobType == "web_shot" || jobType == "serve" || jobType == "view"
    }

    private var stages: [String] {
        switch jobType {
        case "web_shot": return ["Load", "Capture", "Upload"]
        case "serve": return ["Load", "Serve", "Upload"]
        case "view": return ["Open", "Capture", "Upload"]
        default: return ["Receive", "Encode", "Verify", "Upload"]
        }
    }

    private var activeIndex: Int {
        isWeb ? phase.webStageIndex : phase.stageIndex
    }

    var body: some View {
        HStack(alignment: .top, spacing: 5) {
            ForEach(stages.indices, id: \.self) { index in
                VStack(alignment: .leading, spacing: 4) {
                    Rectangle()
                        .fill(index <= activeIndex ? LiveTheme.accent : LiveTheme.border)
                        .frame(height: 2)
                    Text(stages[index])
                        .font(.system(size: 9, weight: index == activeIndex ? .medium : .regular))
                        .foregroundStyle(index <= activeIndex ? LiveTheme.textSecondary : LiveTheme.textTertiary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

private func phaseTint(for phase: JobActivityAttributes.ContentState.Phase) -> Color {
    switch phase {
    case .completed, .receiving, .loading, .capturing, .serving, .viewing, .encoding, .verifying, .uploading:
        return LiveTheme.accent
    case .failed: return LiveTheme.danger
    case .interrupted, .canceled: return LiveTheme.warning
    }
}

private func iconName(for phase: JobActivityAttributes.ContentState.Phase) -> String {
    switch phase {
    case .receiving: return "arrow.down.circle"
    case .loading: return "globe"
    case .capturing: return "camera"
    case .serving: return "server.rack"
    case .viewing: return "eye"
    case .encoding: return "waveform.path.ecg"
    case .verifying: return "checkmark.shield"
    case .uploading: return "arrow.up.circle"
    case .completed: return "checkmark.circle.fill"
    case .failed: return "exclamationmark.triangle.fill"
    case .interrupted, .canceled: return "pause.circle.fill"
    }
}

private func compactText(for state: JobActivityAttributes.ContentState) -> String {
    if state.isActive {
        return JobActivityFormat.percent(state.overall)
    }
    switch state.phase {
    case .completed: return "100%"
    case .failed: return "!"
    default: return "—"
    }
}

// MARK: - Palette

/// The console palette from the app, kept local so the widget extension does
/// not depend on app sources.
private enum LiveTheme {
    static let background = Color(hex: 0x101316)
    static let border = Color(hex: 0x242A2F)
    static let accent = Color(hex: 0x63E6A4)
    static let textPrimary = Color(hex: 0xE9EDEB)
    static let textSecondary = Color(hex: 0x9CA6AB)
    static let textTertiary = Color(hex: 0x7B868D)
    static let warning = Color(hex: 0xE7B65D)
    static let danger = Color(hex: 0xF07C78)
}

private extension Color {
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            opacity: 1.0
        )
    }
}
