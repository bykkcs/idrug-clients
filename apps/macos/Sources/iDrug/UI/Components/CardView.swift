import SwiftUI

public struct LocationCardView: View {
    public let entry: Entry
    public let latency: UInt64?
    public let isMeasuring: Bool
    public let onSelect: () -> Void
    public let onFavorite: () -> Void
    public let onMenu: () -> Void
    
    @Environment(\.materialTheme) var theme
    @State private var isHovered = false
    
    public init(
        entry: Entry,
        latency: UInt64?,
        isMeasuring: Bool = false,
        onSelect: @escaping () -> Void,
        onFavorite: @escaping () -> Void,
        onMenu: @escaping () -> Void
    ) {
        self.entry = entry
        self.latency = latency
        self.isMeasuring = isMeasuring
        self.onSelect = onSelect
        self.onFavorite = onFavorite
        self.onMenu = onMenu
    }
    
    private var isSmart: Bool {
        Presentation.isSmart(entry)
    }
    
    private var hasApple: Bool {
        entry.name.contains("🍏")
    }
    
    private var countryCode: String {
        Presentation.countryCode(for: entry.name)
    }
    
    private var pingColor: Color {
        if isMeasuring && latency == nil {
            return theme.primary
        }
        guard latency != nil else { return theme.muted }
        return entry.selected ? theme.onSecondary : theme.primary
    }
    
    private var latencyLabel: String {
        if isMeasuring && latency == nil {
            return "..."
        }
        return latency.map { "\($0) ms" } ?? "—"
    }
    
    @ViewBuilder
    private var leadingIcon: some View {
        if isSmart {
            Text(entry.name.contains("🛟") ? "🛟" : "🧠")
                .font(.system(size: 26))
                .frame(width: 36, height: 36, alignment: .leading)
        } else if !countryCode.isEmpty {
            FlagView(code: countryCode, size: 34)
        } else {
            Text("🌐")
                .font(.system(size: 26))
                .frame(width: 36, height: 36, alignment: .leading)
        }
    }
    
    public var body: some View {
        Button(action: onSelect) {
            ZStack(alignment: .topTrailing) {
                VStack(alignment: .leading, spacing: 10) {
                    // Top row: Leading icon (Brain for Smart, Flag or Globe for Standard)
                    HStack(spacing: 8) {
                        leadingIcon
                        Spacer()
                    }
                    .frame(height: 36)
                    
                    Spacer(minLength: 4)
                    
                    // Middle & Bottom rows: Title + Metadata/Latency
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            if isSmart && !countryCode.isEmpty {
                                FlagView(code: countryCode, size: 18)
                            }
                            Text(entry.locationName + (!isSmart && hasApple ? " 🍏" : ""))
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(entry.selected ? theme.onSecondary : theme.text)
                                .lineLimit(1)
                        }
                        
                        HStack(spacing: 6) {
                            Text(Presentation.formatProtocolTransport(for: entry))
                                .font(.system(size: 12))
                                .foregroundColor(entry.selected ? theme.onSecondary.opacity(0.85) : theme.muted)
                                .lineLimit(1)
                            
                            Spacer()
                            
                            Text(latencyLabel)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(pingColor)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(16)
                
                // Top trailing options menu button (matching mobile UI)
                HStack(spacing: 2) {
                    if entry.favorite {
                        Button(action: onFavorite) {
                            IconView("star", color: Color(red: 1.0, green: 0.81, blue: 0.0), size: 15)
                                .frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    
                    Button(action: onMenu) {
                        VStack(spacing: 3) {
                            Circle().fill(theme.muted).frame(width: 3.2, height: 3.2)
                            Circle().fill(theme.muted).frame(width: 3.2, height: 3.2)
                            Circle().fill(theme.muted).frame(width: 3.2, height: 3.2)
                        }
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(10)
            }
            .frame(height: 138)
            .background(entry.selected ? theme.secondary : (isHovered ? theme.high : theme.container))
            .clipShape(RoundedRectangle(cornerRadius: 24))
            .overlay(
                RoundedRectangle(cornerRadius: 24)
                    .stroke(entry.selected ? theme.primary.opacity(0.3) : Color.clear, lineWidth: 1.5)
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}
