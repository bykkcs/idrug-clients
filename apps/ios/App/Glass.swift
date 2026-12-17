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
                    .buttonBorderShape(.circle)
            } else {
                self.buttonStyle(.bordered)
                    .tint(Color.drugLeaf)
                    .buttonBorderShape(.circle)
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
                .buttonBorderShape(.circle)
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

struct SessionMetrics: View {
    let start: Date
    let counters: [String]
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
                .padding(.horizontal, 4)
            VStack(alignment: .leading, spacing: 8) { values }
                .padding(.horizontal, 4)
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        .contentTransition(reduceMotion ? .identity : .numericText())
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: counters)
    }
}
