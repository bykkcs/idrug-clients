import SwiftUI

public struct PowerButton: View {
    public let phase: Phase
    public let customLabel: String?
    public let customIcon: String?
    public let action: () -> Void
    
    @Environment(\.materialTheme) var theme
    @State private var rotation: Double = 0
    @State private var isHovered = false
    
    public init(
        phase: Phase,
        customLabel: String? = nil,
        customIcon: String? = nil,
        action: @escaping () -> Void
    ) {
        self.phase = phase
        self.customLabel = customLabel
        self.customIcon = customIcon
        self.action = action
    }
    
    private var isConnecting: Bool {
        phase == .preparing || phase == .verifying || phase == .recovering
    }
    
    private var isConnected: Bool {
        phase == .connected
    }
    
    public var body: some View {
        Button(action: action) {
            ZStack {
                // Outer pulsing / border ring
                Circle()
                    .stroke(borderColor, lineWidth: isConnected ? 4 : 2)
                    .frame(width: 104, height: 104)
                
                if isConnecting {
                    Circle()
                        .trim(from: 0, to: 0.7)
                        .stroke(theme.primary, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .frame(width: 104, height: 104)
                        .rotationEffect(.degrees(rotation))
                        .onAppear {
                            withAnimation(.linear(duration: 1.2).repeatForever(autoreverses: false)) {
                                rotation = 360
                            }
                        }
                }
                
                // Background circle
                Circle()
                    .fill(bgColor)
                    .frame(width: 90, height: 90)
                    .scaleEffect(isHovered ? 1.03 : 1.0)
                
                // Icon & Label
                VStack(spacing: 4) {
                    if let icon = customIcon {
                        IconView(icon, color: iconColor, size: 28)
                    } else {
                        IconView("power", color: iconColor, size: 32, strokeWidth: 2.2)
                    }
                    
                    if let label = customLabel {
                        Text(label)
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(iconColor)
                    }
                }
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
    
    private var bgColor: Color {
        if isConnected {
            return theme.primary
        } else if isConnecting {
            return theme.primaryContainer
        } else if phase == .failed {
            return theme.error.opacity(0.15)
        } else {
            return theme.container
        }
    }
    
    private var borderColor: Color {
        if isConnected {
            return theme.primary.opacity(0.4)
        } else if isConnecting {
            return theme.primary.opacity(0.2)
        } else if phase == .failed {
            return theme.error
        } else {
            return theme.outline.opacity(0.3)
        }
    }
    
    private var iconColor: Color {
        if isConnected {
            return theme.onPrimary
        } else if isConnecting {
            return theme.primary
        } else if phase == .failed {
            return theme.error
        } else {
            return theme.text
        }
    }
}
