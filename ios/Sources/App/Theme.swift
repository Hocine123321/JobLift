import SwiftUI
import Dispatch
import UIKit

/// Visual system for JobLift.
///
/// Direction: a quiet broadcast-engineering console, not a SaaS dashboard.
/// Charcoal surfaces in Dark, cool paper surfaces in Day, one phosphor-green
/// live signal, SF Pro for language and SF Mono only for actual machine data
/// (timecode, byte counts, IDs). The memorable element is the render timecode
/// + stage rail on the dashboard.
///
/// Every palette token resolves through the trait collection, so the
/// Automatic, Day and Dark appearance choices re-color the whole app at once.
enum Theme {
    static let background = adaptive(dark: 0x070809, light: 0xF2F4F3)
    static let surface = adaptive(dark: 0x101316, light: 0xFFFFFF)
    static let surfaceRaised = adaptive(dark: 0x161B1F, light: 0xE8ECEA)
    static let surfaceQuiet = adaptive(dark: 0x0C0F11, light: 0xECEFED)
    static let border = adaptive(dark: 0x242A2F, light: 0xD9DEDB)
    static let borderStrong = adaptive(dark: 0x333B42, light: 0xC1C9C4)

    static let accent = adaptive(dark: 0x63E6A4, light: 0x0B7A50)
    static let accentDim = adaptive(dark: 0x1D6A4B, light: 0x7FC9A8)
    static let accentWash = adaptive(dark: 0x0D2A1F, light: 0xE1F3EA)
    /// Text and symbols drawn on top of `accent`.
    static let onAccent = adaptive(dark: 0x070809, light: 0xFFFFFF)

    static let textPrimary = adaptive(dark: 0xE9EDEB, light: 0x101512)
    static let textSecondary = adaptive(dark: 0x9CA6AB, light: 0x4B554F)
    static let textTertiary = adaptive(dark: 0x7B868D, light: 0x69736D)

    static let warning = adaptive(dark: 0xE7B65D, light: 0x8A5B03)
    static let danger = adaptive(dark: 0xF07C78, light: 0xB63834)
    static let info = adaptive(dark: 0x7DB6E8, light: 0x1D659E)

    /// Shadow under the one raised panel. Softer in Day, where a heavy black
    /// drop shadow would read as grime.
    static let panelShadow = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 0, alpha: 0.28)
            : UIColor(white: 0, alpha: 0.10)
    })

    static let cornerLarge: CGFloat = 20
    static let cornerMedium: CGFloat = 14
    static let cornerSmall: CGFloat = 10

    private static func adaptive(dark: UInt32, light: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark ? UIColor(hex: dark) : UIColor(hex: light)
        })
    }

    static func sans(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .default)
    }

    static func display(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .default)
    }

    static func mono(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

private extension UIColor {
    convenience init(hex: UInt32) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255.0,
            green: CGFloat((hex >> 8) & 0xFF) / 255.0,
            blue: CGFloat(hex & 0xFF) / 255.0,
            alpha: 1.0
        )
    }
}

// MARK: - Structure

struct SurfaceCard<Content: View>: View {
    var padding: CGFloat
    var radius: CGFloat
    var borderColor: Color
    let content: Content

    init(
        padding: CGFloat = 16,
        radius: CGFloat = Theme.cornerMedium,
        borderColor: Color = Theme.border,
        @ViewBuilder content: () -> Content
    ) {
        self.padding = padding
        self.radius = radius
        self.borderColor = borderColor
        self.content = content()
    }

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface)
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .stroke(borderColor, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

/// The one panel that is allowed to sit above the page with a shadow.
struct PrimaryPanel<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: Theme.cornerLarge, style: .continuous)
                    .fill(Theme.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.cornerLarge, style: .continuous)
                    .stroke(Theme.borderStrong, lineWidth: 1)
            )
            .shadow(color: Theme.panelShadow, radius: 18, x: 0, y: 10)
    }
}

struct PageHeader<Accessory: View>: View {
    let title: String
    let subtitle: String
    let accessory: Accessory

    init(title: String, subtitle: String, @ViewBuilder accessory: () -> Accessory) {
        self.title = title
        self.subtitle = subtitle
        self.accessory = accessory()
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(title)
                    .font(Theme.display(30))
                    .tracking(-0.6)
                    .foregroundStyle(Theme.textPrimary)
                Text(subtitle)
                    .font(Theme.sans(13))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            accessory
        }
    }
}

extension PageHeader where Accessory == EmptyView {
    init(title: String, subtitle: String) {
        self.init(title: title, subtitle: subtitle) { EmptyView() }
    }
}

struct SectionLabel: View {
    let text: String
    var trailing: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(text)
                .font(Theme.sans(12, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
            Spacer(minLength: 8)
            if let trailing {
                Text(trailing)
                    .font(Theme.sans(11))
                    .foregroundStyle(Theme.textTertiary)
            }
        }
    }
}

struct Hairline: View {
    var color: Color = Theme.border

    var body: some View {
        Rectangle()
            .fill(color)
            .frame(height: 1)
    }
}

// MARK: - Status

struct StatusPill: View {
    let text: String
    var color: Color = Theme.accent
    var filled: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(filled ? Theme.onAccent : color)
                .frame(width: 5, height: 5)
            Text(text)
                .font(Theme.sans(11, weight: .medium))
                .foregroundStyle(filled ? Theme.onAccent : color)
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(filled ? color : color.opacity(0.09))
        .overlay(
            Capsule().stroke(color.opacity(filled ? 0 : 0.28), lineWidth: 1)
        )
        .clipShape(Capsule())
    }
}

/// A small live indicator with a breathing halo; respects Reduce Motion.
struct LiveDot: View {
    var active: Bool
    var color: Color = Theme.accent
    var size: CGFloat = 6
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        ZStack {
            if active && !reduceMotion {
                Circle()
                    .fill(color.opacity(0.30))
                    .frame(width: size * 2.6, height: size * 2.6)
                    .scaleEffect(pulse ? 1.0 : 0.55)
                    .opacity(pulse ? 0 : 0.8)
                    .animation(
                        .easeOut(duration: 1.6).repeatForever(autoreverses: false),
                        value: pulse
                    )
            }
            Circle()
                .fill(active ? color : Theme.textTertiary)
                .frame(width: size, height: size)
        }
        .frame(width: size * 2.6, height: size * 2.6)
        .onAppear { pulse = true }
        .onChange(of: active) { _, isActive in
            pulse = false
            guard isActive, !reduceMotion else { return }
            DispatchQueue.main.async { pulse = true }
        }
        .accessibilityHidden(true)
    }
}

struct CodecTag: View {
    let text: String
    var tint: Color = Theme.textSecondary

    var body: some View {
        Text(text)
            .font(Theme.mono(10, weight: .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Theme.surfaceRaised)
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .stroke(Theme.border, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}

// MARK: - Data

struct KeyValueRow: View {
    let key: String
    let value: String
    var mono: Bool = true
    var valueColor: Color = Theme.textPrimary

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(key)
                .font(Theme.sans(13))
                .foregroundStyle(Theme.textSecondary)
            Spacer(minLength: 12)
            Text(value)
                .font(mono ? Theme.mono(12) : Theme.sans(13))
                .foregroundStyle(valueColor)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }
}

struct InstrumentCell: View {
    let label: String
    let value: String
    var detail: String?
    var tint: Color = Theme.textPrimary
    var symbol: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 5) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Theme.textTertiary)
                }
                Text(label)
                    .font(Theme.sans(11))
                    .foregroundStyle(Theme.textSecondary)
            }
            Text(value)
                .font(Theme.mono(15, weight: .medium))
                .foregroundStyle(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.65)
                .contentTransition(.numericText())
            if let detail {
                Text(detail)
                    .font(Theme.sans(10))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SystemReading: Identifiable {
    let id: String
    let label: String
    let value: String
    let detail: String?
    let symbol: String?
    let tint: Color

    init(
        label: String,
        value: String,
        detail: String? = nil,
        symbol: String? = nil,
        tint: Color = Theme.textPrimary
    ) {
        self.id = label
        self.label = label
        self.value = value
        self.detail = detail
        self.symbol = symbol
        self.tint = tint
    }
}

/// A row of readings in one instrument strip. No uniform card grid.
struct SystemStrip: View {
    let readings: [SystemReading]

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(readings.indices, id: \.self) { index in
                InstrumentCell(
                    label: readings[index].label,
                    value: readings[index].value,
                    detail: readings[index].detail,
                    tint: readings[index].tint,
                    symbol: readings[index].symbol
                )
                if index < readings.count - 1 {
                    Rectangle()
                        .fill(Theme.border)
                        .frame(width: 1, height: 36)
                        .padding(.horizontal, 10)
                }
            }
        }
        .padding(.vertical, 14)
        .overlay(alignment: .top) { Hairline() }
        .overlay(alignment: .bottom) { Hairline() }
    }
}

// MARK: - Progress

struct ThinProgressBar: View {
    let value: Double
    var tint: Color = Theme.accent
    var height: CGFloat = 4

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.border)
                Capsule()
                    .fill(tint)
                    .frame(width: CGFloat(max(0, min(1, value))) * proxy.size.width)
            }
        }
        .frame(height: height)
        .animation(.easeOut(duration: 0.3), value: value)
    }
}

/// The real stages of a job. Video jobs show receive / encode / verify /
/// upload; web jobs show the three stages that actually happen on the phone.
struct StageRail: View {
    let stage: String
    var jobType: String? = nil
    var compact: Bool = false

    private var webKind: WebJobKind? {
        jobType.flatMap(WebJobKind.init(rawValue:))
    }

    private var stages: [(key: String, label: String)] {
        switch webKind {
        case .webShot:
            return [("loading", "Load"), ("capturing", "Capture"), ("uploading", "Upload")]
        case .serve:
            return [("loading", "Start"), ("serving", "Serve"), ("uploading", "Upload")]
        case .view:
            return [("loading", "Open"), ("viewing", "Capture"), ("uploading", "Upload")]
        case .none:
            return [
                ("downloading", "Receive"),
                ("encoding", "Encode"),
                ("verifying", "Verify"),
                ("uploading", "Upload"),
            ]
        }
    }

    private var activeIndex: Int {
        if webKind != nil {
            switch stage {
            case "downloading", "loading", "queued", "claimed": return 0
            case "uploading", "completed": return 2
            default: return 1
            }
        }
        switch stage {
        case "validating": return 1
        case "encoding": return 1
        case "verifying": return 2
        case "uploading": return 3
        case "completed": return 3
        default: return 0
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            ForEach(stages.indices, id: \.self) { index in
                VStack(alignment: .leading, spacing: 6) {
                    Rectangle()
                        .fill(index <= activeIndex ? Theme.accent : Theme.border)
                        .frame(height: 2)
                    Text(stages[index].label)
                        .font(Theme.sans(compact ? 10 : 11, weight: index == activeIndex ? .medium : .regular))
                        .foregroundStyle(index <= activeIndex ? Theme.textSecondary : Theme.textTertiary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

struct TimecodeDisplay: View {
    let elapsed: Double?
    let total: Double?
    var compact: Bool = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(Format.timecode(elapsed))
                .font(Theme.mono(compact ? 24 : 34, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(Theme.textPrimary)
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text("of \(Format.timecode(total))")
                .font(Theme.mono(10))
                .foregroundStyle(Theme.textTertiary)
        }
    }
}

// MARK: - Connection

/// Phone-to-PC signal path built from real nodes, not a decorative gradient.
struct SignalPathView: View {
    let connected: Bool
    let phoneLabel: String
    let serverLabel: String
    let address: String

    var body: some View {
        HStack(spacing: 12) {
            node(
                symbol: "iphone",
                title: phoneLabel,
                detail: "This iPhone",
                active: true
            )
            VStack(spacing: 7) {
                HStack(spacing: 4) {
                    ForEach(0..<7, id: \.self) { index in
                        Circle()
                            .fill(connected ? Theme.accent.opacity(index == 3 ? 1 : 0.35) : Theme.borderStrong)
                            .frame(width: 3, height: 3)
                    }
                }
                Text(connected ? "paired" : "not paired")
                    .font(Theme.sans(10))
                    .foregroundStyle(connected ? Theme.accent : Theme.textTertiary)
            }
            .frame(maxWidth: .infinity)
            node(
                symbol: "desktopcomputer",
                title: serverLabel,
                detail: address,
                active: connected
            )
        }
    }

    private func node(symbol: String, title: String, detail: String, active: Bool) -> some View {
        VStack(spacing: 7) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .light))
                .foregroundStyle(active ? Theme.textPrimary : Theme.textTertiary)
                .frame(width: 44, height: 36)
                .background(Theme.surfaceRaised)
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .stroke(active ? Theme.borderStrong : Theme.border, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            Text(title)
                .font(Theme.sans(10, weight: .medium))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(detail)
                .font(Theme.sans(10))
                .foregroundStyle(Theme.textTertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(width: 104)
    }
}

// MARK: - Actions

struct PrimaryButtonStyle: ButtonStyle {
    var destructive: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.sans(14, weight: .semibold))
            .foregroundStyle(Theme.onAccent)
            .frame(maxWidth: .infinity, minHeight: 46)
            .padding(.vertical, 2)
            .background(destructive ? Theme.danger : Theme.accent)
            .opacity(configuration.isPressed ? 0.72 : 1)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
    }
}

struct SecondaryButtonStyle: ButtonStyle {
    var tint: Color = Theme.textPrimary

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.sans(13, weight: .medium))
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity, minHeight: 44)
            .padding(.vertical, 2)
            .background(Theme.surfaceRaised)
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(Theme.borderStrong, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

struct EmptyState: View {
    let symbol: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 9) {
            Image(systemName: symbol)
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(Theme.textTertiary)
            Text(title)
                .font(Theme.sans(15, weight: .medium))
                .foregroundStyle(Theme.textPrimary)
            Text(message)
                .font(Theme.sans(12))
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 26)
    }
}
