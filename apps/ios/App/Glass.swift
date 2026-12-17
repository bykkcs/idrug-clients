import SwiftUI
import UIKit

extension Color {
    // Sampled from the top, center and base of the brand cloud.
    private static func leaf(_ original: Int, light: Int) -> Color {
        Color(uiColor: UIColor { traits in
            let rgb = traits.userInterfaceStyle == .dark ? original : light
            return UIColor(red: CGFloat((rgb >> 16) & 255) / 255,
                           green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }

    static let drugLime = leaf(0x89D27A, light: 0x346E27)
    static let drugLeaf = leaf(0x77C985, light: 0x236D39)
    static let drugMint = leaf(0x62BE91, light: 0x166844)
    static let drugForest = Color(red: 0.09, green: 0.39, blue: 0.23)
}

/// Native iOS 26 Liquid Glass helpers with graceful iOS 17–18 system material fallbacks.
/// Follows Apple HIG: Liquid Glass is reserved for interactive controls, floating bars, and hero surfaces,
/// never stacked glass-on-glass inside list content rows.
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

extension View {
    @ViewBuilder func liquidGlassOrb(tint: Color, active: Bool) -> some View {
        if #available(iOS 26, *) {
            self.glassEffect(
                .regular.tint(tint.opacity(active ? 0.44 : 0.19)).interactive(),
                in: .circle
            )
        } else {
            self.background(.ultraThinMaterial, in: Circle())
                .background(tint.opacity(active ? 0.22 : 0.08), in: Circle())
                .overlay(
                    Circle().strokeBorder(
                        active ? tint.opacity(0.45) : Color.primary.opacity(0.1),
                        lineWidth: 1
                    )
                )
                .shadow(color: Color.black.opacity(0.08), radius: 16, y: 6)
        }
    }

    @ViewBuilder func liquidGlassCapsule(tint: Color? = nil, interactive: Bool = false) -> some View {
        if #available(iOS 26, *) {
            if let tint {
                if interactive {
                    self.glassEffect(.regular.tint(tint.opacity(0.22)).interactive(), in: .capsule)
                } else {
                    self.glassEffect(.regular.tint(tint.opacity(0.18)), in: .capsule)
                }
            } else if interactive {
                self.glassEffect(.regular.interactive(), in: .capsule)
            } else {
                self.glassEffect(.regular, in: .capsule)
            }
        } else {
            self.background(.regularMaterial, in: Capsule())
                .background((tint ?? .clear).opacity(0.12), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        }
    }

    @ViewBuilder func liquidGlassBar() -> some View {
        if #available(iOS 26, *) {
            self.glassEffect(.regular, in: .rect(cornerRadius: 24))
        } else {
            self.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                )
        }
    }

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

    @ViewBuilder func adaptiveTabMinimize() -> some View {
        if #available(iOS 26, *) {
            self.tabBarMinimizeBehavior(.onScrollDown)
        } else {
            self
        }
    }
}

/// Standard Apple Settings-style rounded icon badge using semantic system colors.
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
                .padding(.horizontal, 16).padding(.vertical, 10)
                .liquidGlassCapsule(tint: .drugLeaf)
            VStack(alignment: .leading, spacing: 10) { values }
                .padding(16).liquidGlassBar()
        }
        .font(.subheadline.monospacedDigit().weight(.medium))
        .contentTransition(reduceMotion ? .identity : .numericText())
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: counters)
    }
}
