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
    static let drugForest = leaf(dark: 0x1E6B42, light: 0x175E38, darkHC: 0x155935, lightHC: 0x0D4527)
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

/// For text-only rows. A List's icon column needs a finite width proposal;
/// never measure a system Label with fixedSize() inside ViewThatFits.
struct AdaptiveValueStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                configuration.label.fixedSize()
                Spacer(minLength: 12)
                configuration.content
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                configuration.label
                configuration.content.foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

extension View {
    @ViewBuilder func adaptivePickerStyle(compact: Bool) -> some View {
        if compact {
            self.pickerStyle(.segmented)
        } else {
            self.pickerStyle(.menu)
        }
    }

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
                self.foregroundStyle(.white)
                    .buttonStyle(.glassProminent)
                    .tint(Color.drugForest)
                    .buttonBorderShape(.circle)
            } else {
                self.foregroundStyle(.primary)
                    .buttonStyle(.glass)
                    .tint(Color.gray)
                    .buttonBorderShape(.circle)
            }
        } else if connected {
            self.foregroundStyle(.white)
                .buttonStyle(.borderedProminent)
                .tint(Color.drugForest)
                .circularBorderShape()
        } else {
            self.foregroundStyle(.primary)
                .buttonStyle(.bordered)
                .tint(Color.gray)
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

    /// No scroll-driven hiding: all top-level destinations stay available.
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
                    .font(.largeTitle)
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
                    .controlSize(.large)
                    .buttonStyle(.bordered)
            }
            .fixedSize(horizontal: false, vertical: true)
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
            .font(.callout.weight(.medium))
            .foregroundStyle(color)
            .frame(minWidth: 24, minHeight: 24)
            .accessibilityHidden(true)
    }
}

struct SettingsLabel: View {
    let title: LocalizedStringKey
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

/// Let the list lay out its icon and title under the actual row width.
/// At accessibility sizes the detail gets its own line below the title.
struct IconValueRow: View {
    let title: Text
    let value: Text
    let symbol: String
    let color: Color
    @Environment(\.dynamicTypeSize) private var typeSize

    private var badge: some View {
        SettingsBadge(symbol: symbol, color: color)
    }

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                Label {
                    VStack(alignment: .leading, spacing: 4) {
                        title.foregroundStyle(.primary)
                        value.foregroundStyle(.secondary)
                    }
                } icon: { badge }
            } else {
                LabeledContent {
                    value.foregroundStyle(.secondary)
                } label: {
                    Label { title.foregroundStyle(.primary) } icon: { badge }
                }
            }
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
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
                    .accessibilityHidden(true)
            }
            Text(title)
                .font(.caption.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(tone.color)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

extension Usage {
    nonisolated static func displayBytes<T: BinaryInteger>(_ value: T) -> String {
        formatBytes(value) { NSLocalizedString($0, comment: "Traffic unit") }
    }
}
