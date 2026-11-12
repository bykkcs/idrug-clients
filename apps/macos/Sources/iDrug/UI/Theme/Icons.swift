import SwiftUI

public struct IconView: View {
    public let name: String
    public let color: Color
    public let size: CGFloat
    public let strokeWidth: CGFloat
    
    public init(_ name: String, color: Color = .primary, size: CGFloat = 20, strokeWidth: CGFloat = 1.8) {
        self.name = name
        self.color = color
        self.size = size
        self.strokeWidth = strokeWidth
    }
    
    public var body: some View {
        Group {
            if let sfSymbol = sfSymbolName(for: name) {
                Image(systemName: sfSymbol)
                    .resizable()
                    .scaledToFit()
                    .fontWeight(.medium)
            } else {
                Image(systemName: "circle")
                    .resizable()
                    .scaledToFit()
            }
        }
        .foregroundColor(color)
        .frame(width: size, height: size)
    }
    
    private func sfSymbolName(for lucide: String) -> String? {
        switch lucide {
        case "heart": return "heart.fill"
        case "dots": return "ellipsis"
        case "refresh": return "arrow.clockwise"
        case "gauge": return "gauge.with.needle"
        case "shield": return "shield.fill"
        case "shield-check": return "checkmark.shield.fill"
        case "shield-off": return "shield.slash.fill"
        case "globe": return "globe"
        case "apps": return "square.grid.2x2"
        case "settings": return "gearshape.fill"
        case "game": return "gamecontroller.fill"
        case "user": return "person.crop.circle"
        case "plus": return "plus"
        case "search": return "magnifyingglass"
        case "power": return "power"
        case "star": return "star.fill"
        case "check": return "checkmark"
        case "arrow": return "chevron.right"
        case "back": return "chevron.left"
        case "up": return "chevron.up"
        case "down": return "chevron.down"
        case "sun": return "sun.max.fill"
        case "moon": return "moon.fill"
        case "close": return "xmark"
        case "maximize": return "arrow.up.left.and.arrow.down.right"
        case "minimize": return "minus"
        case "file": return "doc.text"
        case "login": return "arrow.right.to.line"
        case "logout": return "arrow.backward.to.line"
        case "calendar": return "calendar"
        case "credit": return "creditcard.fill"
        case "external": return "arrow.up.right.square"
        case "trash": return "trash.fill"
        case "pencil": return "pencil"
        case "download": return "arrow.down.circle"
        case "send": return "paperplane.fill"
        case "copy": return "doc.on.doc"
        case "users": return "person.2.fill"
        case "gift": return "gift.fill"
        case "mail": return "envelope.fill"
        case "clock": return "clock"
        case "monitor": return "display"
        case "phone": return "iphone"
        case "link": return "link"
        case "info": return "info.circle"
        case "help": return "questionmark.circle"
        case "message": return "bubble.left.and.bubble.right.fill"
        default: return "circle"
        }
    }
}
