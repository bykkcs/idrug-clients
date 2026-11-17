import SwiftUI

public struct FlagView: View {
    public let code: String
    public let size: CGFloat
    
    public init(code: String, size: CGFloat = 36) {
        self.code = code.lowercased()
        self.size = size
    }
    
    public var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.22)
                .fill(Color(white: 0.95))
                .frame(width: size, height: size * 0.72)
                .clipped()
            
            flagContent
                .frame(width: size, height: size * 0.72)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.22))
            
            RoundedRectangle(cornerRadius: size * 0.22)
                .stroke(Color.black.opacity(0.12), lineWidth: 0.5)
                .frame(width: size, height: size * 0.72)
        }
        .frame(width: size, height: size)
    }
    
    @ViewBuilder
    private var flagContent: some View {
        switch code {
        case "eu":
            ZStack {
                Color(red: 0.0, green: 0.2, blue: 0.6)
                Circle()
                    .strokeBorder(Color(red: 1.0, green: 0.8, blue: 0.0), style: StrokeStyle(lineWidth: size * 0.06, dash: [size * 0.04, size * 0.06]))
                    .frame(width: size * 0.42, height: size * 0.42)
            }
        case "no":
            ZStack {
                Color(red: 0.73, green: 0.05, blue: 0.18)
                Rectangle().fill(Color.white).frame(height: size * 0.22)
                HStack {
                    Spacer().frame(width: size * 0.28)
                    Rectangle().fill(Color.white).frame(width: size * 0.22)
                    Spacer()
                }
                Rectangle().fill(Color(red: 0.0, green: 0.13, blue: 0.36)).frame(height: size * 0.11)
                HStack {
                    Spacer().frame(width: size * 0.335)
                    Rectangle().fill(Color(red: 0.0, green: 0.13, blue: 0.36)).frame(width: size * 0.11)
                    Spacer()
                }
            }
        case "gb", "uk":
            ZStack {
                Color(red: 0.0, green: 0.14, blue: 0.49)
                Rectangle().fill(Color.white).frame(height: size * 0.24)
                Rectangle().fill(Color.white).frame(width: size * 0.24)
                Rectangle().fill(Color(red: 0.81, green: 0.08, blue: 0.17)).frame(height: size * 0.14)
                Rectangle().fill(Color(red: 0.81, green: 0.08, blue: 0.17)).frame(width: size * 0.14)
            }
        case "bg":
            VStack(spacing: 0) {
                Color.white
                Color(red: 0.0, green: 0.59, blue: 0.43)
                Color(red: 0.84, green: 0.15, blue: 0.07)
            }
        case "pl":
            VStack(spacing: 0) {
                Color.white
                Color(red: 0.86, green: 0.08, blue: 0.24)
            }
        case "tr":
            ZStack {
                Color(red: 0.89, green: 0.04, blue: 0.09)
                Circle().fill(Color.white).frame(width: size * 0.36)
                Circle().fill(Color(red: 0.89, green: 0.04, blue: 0.09)).frame(width: size * 0.28).offset(x: size * 0.05)
            }
        case "kz":
            ZStack {
                Color(red: 0.0, green: 0.69, blue: 0.79)
                Circle().fill(Color(red: 1.0, green: 0.77, blue: 0.05)).frame(width: size * 0.3)
            }
        case "nl":
            VStack(spacing: 0) {
                Color(red: 0.68, green: 0.11, blue: 0.15)
                Color.white
                Color(red: 0.11, green: 0.29, blue: 0.63)
            }
        case "de":
            VStack(spacing: 0) {
                Color.black
                Color(red: 0.87, green: 0.0, blue: 0.0)
                Color(red: 1.0, green: 0.81, blue: 0.0)
            }
        case "fi":
            ZStack {
                Color.white
                Rectangle().fill(Color(red: 0.0, green: 0.21, blue: 0.53))
                    .frame(height: size * 0.24)
                HStack {
                    Spacer().frame(width: size * 0.3)
                    Rectangle().fill(Color(red: 0.0, green: 0.21, blue: 0.53))
                        .frame(width: size * 0.24)
                    Spacer()
                }
            }
        case "fr":
            HStack(spacing: 0) {
                Color(red: 0.0, green: 0.15, blue: 0.58)
                Color.white
                Color(red: 0.93, green: 0.18, blue: 0.25)
            }
        case "us":
            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    ForEach(0..<7) { i in
                        Color(red: 0.74, green: 0.07, blue: 0.16)
                        if i < 6 { Color.white }
                    }
                }
                Rectangle()
                    .fill(Color(red: 0.06, green: 0.12, blue: 0.36))
                    .frame(width: size * 0.45, height: size * 0.4)
            }
        case "jp":
            ZStack {
                Color.white
                Circle().fill(Color(red: 0.74, green: 0.0, blue: 0.15))
                    .frame(width: size * 0.4)
            }
        case "ru":
            VStack(spacing: 0) {
                Color.white
                Color(red: 0.0, green: 0.22, blue: 0.66)
                Color(red: 0.84, green: 0.09, blue: 0.15)
            }
        case "es":
            VStack(spacing: 0) {
                Color(red: 0.68, green: 0.09, blue: 0.17).frame(height: size * 0.18)
                Color(red: 0.98, green: 0.77, blue: 0.09).frame(height: size * 0.36)
                Color(red: 0.68, green: 0.09, blue: 0.17).frame(height: size * 0.18)
            }
        case "se":
            ZStack {
                Color(red: 0.0, green: 0.42, blue: 0.67)
                Rectangle().fill(Color(red: 1.0, green: 0.81, blue: 0.0))
                    .frame(height: size * 0.2)
                HStack {
                    Spacer().frame(width: size * 0.3)
                    Rectangle().fill(Color(red: 1.0, green: 0.81, blue: 0.0))
                        .frame(width: size * 0.2)
                    Spacer()
                }
            }
        case "ch":
            ZStack {
                Color(red: 0.85, green: 0.08, blue: 0.12)
                Rectangle().fill(Color.white).frame(width: size * 0.16, height: size * 0.5)
                Rectangle().fill(Color.white).frame(width: size * 0.5, height: size * 0.16)
            }
        case "cz":
            ZStack(alignment: .leading) {
                VStack(spacing: 0) {
                    Color.white
                    Color(red: 0.84, green: 0.09, blue: 0.15)
                }
                Path { p in
                    p.move(to: .zero)
                    p.addLine(to: CGPoint(x: size * 0.5, y: size * 0.36))
                    p.addLine(to: CGPoint(x: 0, y: size * 0.72))
                    p.closeSubpath()
                }
                .fill(Color(red: 0.07, green: 0.27, blue: 0.55))
            }
        default:
            ZStack {
                Color(white: 0.9)
                IconView("globe", color: .gray, size: size * 0.5)
            }
        }
    }
}
