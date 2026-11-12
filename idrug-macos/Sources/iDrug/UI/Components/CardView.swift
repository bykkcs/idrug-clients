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
    
    private var countryCode: String {
        Presentation.countryCode(for: entry.name)
    }
    
    private var pingColor: Color {
        if isMeasuring && latency == nil {
            return theme.primary
        }
        guard let ms = latency else { return theme.outline }
        if ms < 100 { return Color(red: 0.2, green: 0.66, blue: 0.32) }
        if ms < 200 { return Color(red: 0.98, green: 0.74, blue: 0.01) }
        return theme.error
    }
    
    private var latencyLabel: String {
        if isMeasuring && latency == nil {
            return "..."
        }
        return latency.map { "\($0) мс" } ?? "—"
    }
    
    public var body: some View {
        Button(action: onSelect) {
            ZStack(alignment: .bottomTrailing) {
                VStack(alignment: .leading, spacing: 12) {
                    // Header row: Flag, checkmark, ping
                    HStack(spacing: 8) {
                        FlagView(code: countryCode, size: 36)
                        
                        if entry.selected {
                            ZStack {
                                Circle().fill(theme.primary).frame(width: 18, height: 18)
                                IconView("check", color: theme.onPrimary, size: 10)
                            }
                        }
                        
                        Spacer()
                        
                        HStack(spacing: 5) {
                            Circle().fill(pingColor).frame(width: 6, height: 6)
                            Text(latencyLabel)
                                .font(.system(size: 12))
                                .foregroundColor(entry.selected ? theme.onSecondary : pingColor)
                        }
                    }
                    .frame(height: 36)
                    
                    // Location info
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.locationName)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(entry.selected ? theme.onSecondary : theme.text)
                            .lineLimit(1)
                        
                        let proto = entry.protocol.caseInsensitiveCompare("amneziawg") == .orderedSame ? "AmneziaWG" : entry.protocol.uppercased()
                        Text("\(proto)\(entry.selected ? " · выбрана" : "")")
                            .font(.system(size: 12))
                            .foregroundColor(theme.muted)
                    }
                    
                    Spacer()
                }
                .padding(16)
                
                // Bottom trailing action buttons (favorite & options)
                HStack(spacing: 4) {
                    Button(action: onFavorite) {
                        IconView(entry.favorite ? "star" : "star", color: entry.favorite ? Color(red: 1.0, green: 0.81, blue: 0.0) : theme.muted, size: 16)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    
                    Button(action: onMenu) {
                        IconView("dots", color: theme.muted, size: 16)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(10)
            }
            .frame(height: 144)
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
