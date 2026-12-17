import SwiftUI
import UIKit

// MARK: - Brand Palette (adaptive light, dark and increased contrast)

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

// MARK: - System-provided chrome and controls

extension View {
    /// Circular border shape on iOS 17+, capsule fallback on iOS 16 (renders circular on square labels).
    @ViewBuilder func circularBorderShape() -> some View {
        if #available(iOS 17, *) {
            self.buttonBorderShape(.circle)
        } else {
            self.buttonBorderShape(.capsule)
        }
    }

    /// A native circular button for the main connection action. The system owns
    /// the material, optical effects, press animation and accessibility variants.
    @ViewBuilder func connectionButtonStyle(connected: Bool) -> some View {
        if #available(iOS 26, *) {
            if connected {
                self.buttonStyle(.glassProminent)
                    .tint(Color.drugForest)
                    .buttonBorderShape(.circle)
            } else {
                self.buttonStyle(.glass)
                    .tint(Color.drugLeaf)
                    .buttonBorderShape(.circle)
            }
        } else {
            // Previous OS versions use their own standard controls, not simulated glass.
            if connected {
                self.buttonStyle(.borderedProminent)
                    .tint(Color.drugForest)
                    .circularBorderShape()
            } else {
                self.buttonStyle(.bordered)
                    .tint(Color.drugLeaf)
                    .circularBorderShape()
            }
        }
    }

    /// The support affordance is navigation chrome, not a content card.
    @ViewBuilder func supportButtonStyle() -> some View {
        if #available(iOS 26, *) {
            self.buttonStyle(.glass)
                .buttonBorderShape(.circle)
        } else {
            self.buttonStyle(.bordered)
                .circularBorderShape()
        }
    }

    /// A single glass surface for the chat input accessory. Its child controls
    /// use normal content styles; they must never have a second glass effect.
    @ViewBuilder func chatComposerSurface() -> some View {
        if #available(iOS 26, *) {
            self.glassEffect(.regular, in: .rect(cornerRadius: 24))
        } else {
            self.background(Color(uiColor: .secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        }
    }

    func contentPrimaryButton() -> some View {
        self.buttonStyle(.borderedProminent)
            .tint(Color.drugForest)
            .controlSize(.large)
    }

    func contentSecondaryButton() -> some View {
        self.buttonStyle(.bordered)
    }

    /// No scroll-driven hiding: all four top-level destinations stay available.
    @ViewBuilder func fixedTabBar() -> some View {
        if #available(iOS 26, *) {
            self.tabBarMinimizeBehavior(.never)
        } else {
            self
        }
    }

    @ViewBuilder func adaptiveSelectionHaptic<T: Equatable>(trigger: T) -> some View {
        if #available(iOS 17, *) {
            self.sensoryFeedback(.selection, trigger: trigger)
        } else {
            self
        }
    }

    @ViewBuilder func adaptiveImpactHaptic<T: Equatable>(trigger: T) -> some View {
        if #available(iOS 17, *) {
            self.sensoryFeedback(.impact(flexibility: .soft), trigger: trigger)
        } else {
            self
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

/// A single reusable, accessible action placed above the system tab bar via
/// safeAreaInset on each root destination. No screen coordinates or tab-bar overlay.
struct GlobalSupportButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.title2)
                .foregroundStyle(Color.drugLeaf)
                .frame(minWidth: 44, minHeight: 44)
        }
        .supportButtonStyle()
        .accessibilityLabel("Поддержка")
        .accessibilityHint("Открывает чат с поддержкой")
        .accessibilityIdentifier("tab.support")
        .padding(.trailing, 16)
        .padding(.bottom, 6)
    }
}

// MARK: - iOS 16+ Native Empty State Helper

struct EmptyStateView<Actions: View>: View {
    let title: String
    let systemImage: String
    let description: String?
    @ViewBuilder let actions: Actions

    init(_ title: String, systemImage: String, description: String? = nil, @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.systemImage = systemImage
        self.description = description
        self.actions = actions()
    }

    var body: some View {
        if #available(iOS 17, *) {
            ContentUnavailableView {
                Label(title, systemImage: systemImage)
            } description: {
                if let description { Text(description) }
            } actions: {
                actions
            }
        } else {
            VStack(spacing: 12) {
                Image(systemName: systemImage)
                    .font(.system(size: 38))
                    .foregroundStyle(.secondary)
                    .symbolRenderingMode(.hierarchical)
                Text(title)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                if let description {
                    Text(description)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                actions
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
            .padding(.horizontal, 16)
        }
    }
}

extension EmptyStateView where Actions == EmptyView {
    init(_ title: String, systemImage: String, description: String? = nil) {
        self.init(title, systemImage: systemImage, description: description) { EmptyView() }
    }
}

// MARK: - Shared Apple HIG Content Components

struct SettingsBadge: View {
    let symbol: String
    let color: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: 28, height: 28)
            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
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

/// Traffic counters live outside Client so periodic polling updates only this strip,
/// rather than invalidating the root tab view and location list every two seconds.
@MainActor final class SessionTraffic: ObservableObject {
    @Published private(set) var labels = [String]()
    private var bytes = [UInt64]()

    func update(_ next: [UInt64]) {
        guard bytes != next else { return }
        bytes = next
        labels = next.count == 2 ? next.map(Self.formatBytes) : []
    }

    nonisolated static func formatBytes(_ value: UInt64) -> String {
        let units = ["Б", "КБ", "МБ", "ГБ", "ТБ"]
        var n = Double(value)
        var idx = 0
        while n >= 1024 && idx + 1 < units.count {
            n /= 1024
            idx += 1
        }
        return idx == 0 ? "\(Int(n)) Б" : String(format: "%.1f %@", n, units[idx])
    }
}

struct SessionMetrics: View {
    let start: Date
    @ObservedObject var traffic: SessionTraffic
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder private var values: some View {
        Label {
            Text(start, style: .timer).fixedSize()
        } icon: { Image(systemName: "clock") }
        .accessibilityLabel("Время подключения")
        .accessibilityValue(Text(start, style: .timer))
        if traffic.labels.count == 2 {
            Label(traffic.labels[0], systemImage: "arrow.up")
                .accessibilityLabel("Отправлено \(traffic.labels[0])")
            Label(traffic.labels[1], systemImage: "arrow.down")
                .accessibilityLabel("Получено \(traffic.labels[1])")
        }
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) { values }
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 4)
            VStack(alignment: .leading, spacing: 8) { values }
                .padding(.horizontal, 4)
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        .numericTextTransition(reduceMotion: reduceMotion)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: traffic.labels)
    }
}
