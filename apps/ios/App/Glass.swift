import SwiftUI
import UIKit

// MARK: - Brand Palette (Adaptive Dark/Light + High Contrast AAA)

extension Color {
    private static func leaf(dark: Int, light: Int, darkHC: Int, lightHC: Int) -> Color {
        Color(uiColor: UIColor { traits in
            let isDark = traits.userInterfaceStyle == .dark
            let isHigh = traits.accessibilityContrast == .high
            let rgb = isDark ? (isHigh ? darkHC : dark) : (isHigh ? lightHC : light)
            return UIColor(
                red: CGFloat((rgb >> 16) & 255) / 255,
                green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255,
                alpha: 1
            )
        })
    }

    static let drugLime = leaf(dark: 0x89D27A, light: 0x26611B, darkHC: 0xA8F099, lightHC: 0x16460E)
    static let drugLeaf = leaf(dark: 0x77C985, light: 0x1F6533, darkHC: 0x99E8A7, lightHC: 0x114922)
    static let drugMint = leaf(dark: 0x62BE91, light: 0x145E3E, darkHC: 0x86E0B4, lightHC: 0x0B442B)
    static let drugForest = leaf(dark: 0x1E6B42, light: 0x175E38, darkHC: 0x278855, lightHC: 0x0D4527)
}

enum StatusTone {
    case neutral, accent, success, warning, error

    var color: Color {
        switch self {
        case .neutral: .secondary
        case .accent: .drugMint
        case .success: .drugLime
        case .warning: .orange
        case .error: .red
        }
    }
}

// MARK: - Native iOS 26 Liquid Glass Container & Primitives (Apple HIG)
// Rule 1: Floating chrome & primary interactive controls ONLY — never content rows or cards.
// Rule 2: Zero glass-on-glass nesting and zero manual .stroke() over .glassEffect().
// Rule 3: Every iOS 16–18 fallback adapts to Reduce Transparency & Increased Contrast.

struct LiquidGlassGroup<Content: View>: View {
    var spacing: CGFloat = 16
    @ViewBuilder var content: () -> Content

    var body: some View {
        if #available(iOS 26, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

private struct LiquidGlassOrbModifier: ViewModifier {
    let tint: Color
    let active: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.glassEffect(
                .regular.tint(tint.opacity(active ? 0.34 : 0.16)).interactive(),
                in: .circle
            )
        } else if reduceTransparency {
            content
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: Circle())
                .background(tint.opacity(active ? 0.24 : 0.10), in: Circle())
                .overlay(
                    Circle().strokeBorder(
                        active ? tint : Color(uiColor: .separator),
                        lineWidth: contrast == .increased ? 2 : 1.25
                    )
                )
        } else {
            content
                .background(.ultraThinMaterial, in: Circle())
                .background(tint.opacity(active ? 0.22 : 0.08), in: Circle())
                .overlay(
                    Circle().strokeBorder(
                        active ? tint.opacity(contrast == .increased ? 0.85 : 0.45)
                               : Color.primary.opacity(contrast == .increased ? 0.35 : 0.12),
                        lineWidth: contrast == .increased ? 1.5 : 1
                    )
                )
                .shadow(color: Color.black.opacity(0.08), radius: 14, y: 6)
        }
    }
}

private struct LiquidGlassBarModifier: ViewModifier {
    let tint: Color?
    let cornerRadius: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            if let tint {
                content.glassEffect(.regular.tint(tint.opacity(0.16)), in: .rect(cornerRadius: cornerRadius))
            } else {
                content.glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
            }
        } else if reduceTransparency {
            content
                .background(
                    Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(
                            Color(uiColor: .separator),
                            lineWidth: contrast == .increased ? 1.5 : 1
                        )
                )
        } else {
            content
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .background(
                    (tint ?? .clear).opacity(0.10),
                    in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(
                            Color.primary.opacity(contrast == .increased ? 0.35 : 0.09),
                            lineWidth: contrast == .increased ? 1 : 0.5
                        )
                )
        }
    }
}

extension View {
    func liquidGlassOrb(tint: Color, active: Bool) -> some View {
        modifier(LiquidGlassOrbModifier(tint: tint, active: active))
    }

    func liquidGlassBar(tint: Color? = nil, cornerRadius: CGFloat = 24) -> some View {
        modifier(LiquidGlassBarModifier(tint: tint, cornerRadius: cornerRadius))
    }

    /// Floating chrome CTA buttons (use ONLY on clear/floating backgrounds, never inside opaque grouped cards).
    @ViewBuilder func glassPrimaryButton() -> some View {
        if #available(iOS 26, *) {
            self.buttonStyle(.glassProminent).tint(Color.drugForest).foregroundStyle(.white)
        } else {
            self.buttonStyle(.borderedProminent).tint(Color.drugForest)
        }
    }

    @ViewBuilder func glassSecondaryButton() -> some View {
        if #available(iOS 26, *) {
            self.buttonStyle(.glass)
        } else {
            self.buttonStyle(.bordered)
        }
    }

    /// Content-layer CTA buttons (safe inside opaque `.insetGrouped` cards without violating HIG chrome rules).
    func contentPrimaryButton() -> some View {
        self.buttonStyle(.borderedProminent).tint(Color.drugForest)
    }

    func contentSecondaryButton() -> some View {
        self.buttonStyle(.bordered)
    }

    @ViewBuilder func adaptiveTabMinimize() -> some View {
        if #available(iOS 26, *) {
            // Keep the full native Liquid Glass Tab Bar intact without collapsing into a single left icon.
            self.tabBarMinimizeBehavior(.never)
        } else {
            self
        }
    }

    @ViewBuilder func softScrollEdge() -> some View {
        if #available(iOS 26, *) {
            self.scrollEdgeEffectStyle(.soft, for: .all)
        } else {
            self
        }
    }

    @ViewBuilder func glassMorphID<ID: Hashable & Sendable>(_ id: ID, in namespace: Namespace.ID) -> some View {
        if #available(iOS 26, *) {
            self.glassEffectID(id, in: namespace)
        } else {
            self
        }
    }

    @ViewBuilder func glassMorphTransition(reduceMotion: Bool = false) -> some View {
        if #available(iOS 26, *), !reduceMotion {
            self.glassEffectTransition(.matchedGeometry)
        } else {
            self
        }
    }

    @ViewBuilder func adaptiveSelectionHaptic<T: Equatable>(trigger: T) -> some View {
        if #available(iOS 17, *) {
            self.sensoryFeedback(.selection, trigger: trigger)
        } else {
            self.onChange(of: trigger) { _ in
                UISelectionFeedbackGenerator().selectionChanged()
            }
        }
    }

    @ViewBuilder func adaptiveImpactHaptic<T: Equatable>(trigger: T) -> some View {
        if #available(iOS 17, *) {
            self.sensoryFeedback(.impact(flexibility: .soft), trigger: trigger)
        } else {
            self.onChange(of: trigger) { _ in
                UIImpactFeedbackGenerator(style: .soft).impactOccurred()
            }
        }
    }

    @ViewBuilder func numericTextTransition(reduceMotion: Bool) -> some View {
        if #available(iOS 16.1, *), !reduceMotion {
            self.contentTransition(.numericText())
        } else {
            self
        }
    }
}

// MARK: - iOS 16+ Native Empty State Helper

struct EmptyStateView<Actions: View>: View {
    let title: String
    let systemImage: String
    let description: String
    @ViewBuilder var actions: () -> Actions

    init(
        _ title: String,
        systemImage: String,
        description: String,
        @ViewBuilder actions: @escaping () -> Actions = { EmptyView() }
    ) {
        self.title = title
        self.systemImage = systemImage
        self.description = description
        self.actions = actions
    }

    var body: some View {
        if #available(iOS 17, *) {
            ContentUnavailableView {
                Label(title, systemImage: systemImage)
            } description: {
                Text(description)
            } actions: {
                actions()
            }
        } else {
            VStack(spacing: 12) {
                Image(systemName: systemImage)
                    .font(.system(size: 40))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Text(description)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                actions()
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
            .padding(.horizontal, 16)
        }
    }
}

// MARK: - Shared Apple HIG Content Components

struct SettingsBadge: View {
    let symbol: String
    let color: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 28, height: 28)
            .background(color.gradient, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct SettingsLabel: View {
    let title: String
    let symbol: String
    let color: Color

    var body: some View {
        Label {
            Text(title)
        } icon: {
            SettingsBadge(symbol: symbol, color: color)
        }
    }
}

struct ContentBadgePill: View {
    let title: String
    let symbol: String?
    let tone: StatusTone

    init(_ title: String, symbol: String? = nil, tone: StatusTone = .accent) {
        self.title = title
        self.symbol = symbol
        self.tone = tone
    }

    var body: some View {
        HStack(spacing: 4) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.caption2.weight(.semibold))
            }
            Text(title)
                .font(.caption.weight(.semibold))
        }
        .foregroundStyle(tone.color)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(tone.color.opacity(0.14), in: Capsule())
    }
}

// Do not invalidate the entire tab hierarchy on every traffic sample.
@MainActor final class SessionTraffic: ObservableObject {
    @Published private(set) var labels: [String] = []
    private var bytes: [UInt64] = []

    func update(_ values: [UInt64]) {
        guard bytes != values else { return }
        bytes = values
        let formatted = values.map { Self.formatBytes($0) }
        if labels != formatted { labels = formatted }
    }

    nonisolated static func formatBytes<T: BinaryInteger>(_ count: T) -> String {
        if count == 0 { return "0 Б" }
        var n = Double(count), i = 0
        let units = ["Б", "КБ", "МБ", "ГБ", "ТБ", "ПБ"]
        while n >= 1024 && i < units.count - 1 {
            n /= 1024
            i += 1
        }
        return n.formatted(
            .number
                .locale(Locale(identifier: "ru_RU"))
                .precision(.fractionLength(i == 0 ? 0 : 1))
        ) + " " + units[i]
    }
}

/// Content-layer session metrics (zero Liquid Glass inside scrolling list content).
struct SessionMetrics: View {
    let start: Date
    @ObservedObject var traffic: SessionTraffic
    private var counters: [String] { traffic.labels }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder private var values: some View {
        Label {
            Text(start, style: .timer).fixedSize()
        } icon: { Image(systemName: "clock") }
        .accessibilityLabel("Время подключения")
        .accessibilityValue(Text(start, style: .timer))
        if counters.count == 2 {
            Label(counters[0], systemImage: "arrow.up")
                .accessibilityLabel("Отправлено \(counters[0])")
            Label(counters[1], systemImage: "arrow.down")
                .accessibilityLabel("Получено \(counters[1])")
        }
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) { values }
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
            VStack(alignment: .leading, spacing: 6) { values }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                )
        }
        .font(.subheadline.monospacedDigit().weight(.medium))
        .foregroundStyle(.secondary)
        .numericTextTransition(reduceMotion: reduceMotion)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: counters)
    }
}
