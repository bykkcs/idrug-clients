import SwiftUI

public struct MaterialTheme: Sendable {
    public let isLight: Bool
    
    public init(isLight: Bool) {
        self.isLight = isLight
    }
    
    public static func rgb(_ value: UInt32) -> Color {
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b)
    }
    
    public var surface: Color {
        isLight ? Self.rgb(0xf9f7ff) : Self.rgb(0x121318)
    }
    public var low: Color {
        isLight ? Self.rgb(0xf3f1fa) : Self.rgb(0x1a1b20)
    }
    public var container: Color {
        isLight ? Self.rgb(0xedebf4) : Self.rgb(0x1e1f24)
    }
    public var high: Color {
        isLight ? Self.rgb(0xe7e5ee) : Self.rgb(0x292a30)
    }
    public var highest: Color {
        isLight ? Self.rgb(0xe1dfe8) : Self.rgb(0x34343a)
    }
    public var primary: Color {
        isLight ? Self.rgb(0x53669b) : Self.rgb(0xb5c5ff)
    }
    public var primaryContainer: Color {
        isLight ? Self.rgb(0xdce2ff) : Self.rgb(0x3b4e81)
    }
    public var onPrimaryContainer: Color {
        isLight ? Self.rgb(0x0c1b3c) : Self.rgb(0xdce2ff)
    }
    public var onPrimary: Color {
        isLight ? Color.white : Self.rgb(0x233766)
    }
    public var secondary: Color {
        isLight ? Self.rgb(0xdfe2f9) : Self.rgb(0x44485a)
    }
    public var onSecondary: Color {
        isLight ? Self.rgb(0x181b2c) : Self.rgb(0xdfe2f9)
    }
    public var text: Color {
        isLight ? Self.rgb(0x1b1b21) : Self.rgb(0xe3e2ea)
    }
    public var muted: Color {
        isLight ? Self.rgb(0x45464f) : Self.rgb(0xc5c6d0)
    }
    public var outline: Color {
        isLight ? Self.rgb(0x757680) : Self.rgb(0x8f909a)
    }
    public var line: Color {
        isLight ? Self.rgb(0xc5c6d0) : Self.rgb(0x45464f)
    }
    public var error: Color {
        isLight ? Self.rgb(0xba1a1a) : Self.rgb(0xffb4ab)
    }
}
