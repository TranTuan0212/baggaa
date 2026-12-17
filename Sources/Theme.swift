import SwiftUI

enum LVTheme {
    static let fixedServerAPI = "https://api.161.248.146.74.sslip.io"

    static let bgTop = Color(hex: 0x050B14)
    static let bgBottom = Color(hex: 0x0A1525)
    static let cardBg = Color(hex: 0x0F1D30)
    static let panelBg = Color(hex: 0x081220)
    static let cardStroke = Color(hex: 0x1E334D)
    static let primary = Color(hex: 0x2499F5)
    static let primaryDeep = Color(hex: 0x1565C0)
    static let success = Color(hex: 0x38D996)
    static let successBg = Color(hex: 0x0F2F26)
    static let warn = Color(hex: 0xF6B94D)
    static let warnBg = Color(hex: 0x2D2211)
    static let danger = Color(hex: 0xE55365)
    static let dangerBg = Color(hex: 0x2C151D)
    static let textPrimary = Color(hex: 0xF3F7FC)
    static let textSecondary = Color(hex: 0x92ABC7)
    static let textMuted = Color(hex: 0x6882A0)

    static var screenGradient: LinearGradient {
        LinearGradient(colors: [bgTop, bgBottom], startPoint: .top, endPoint: .bottom)
    }

    static var primaryGradient: LinearGradient {
        LinearGradient(colors: [Color(hex: 0x38C6FF), primaryDeep], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            opacity: alpha
        )
    }
}

struct LVBrandMark: View {
    var size: CGFloat = 34
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(LVTheme.primaryGradient)
            Image(systemName: "play.fill")
                .font(.system(size: size * 0.44, weight: .bold))
                .foregroundColor(.white)
                .offset(x: size * 0.04)
            Circle()
                .fill(Color(hex: 0xFF4D6A))
                .frame(width: size * 0.20, height: size * 0.20)
                .offset(x: size * 0.27, y: -size * 0.27)
        }
        .frame(width: size, height: size)
    }
}

struct LVStatusPill: View {
    enum Tone { case live, warn, error, idle }
    let text: String
    let tone: Tone

    private var bg: Color {
        switch tone {
        case .live: return LVTheme.successBg
        case .warn: return LVTheme.warnBg
        case .error: return LVTheme.dangerBg
        case .idle: return Color(hex: 0x14273E)
        }
    }

    private var fg: Color {
        switch tone {
        case .live: return Color(hex: 0x54E8AD)
        case .warn: return LVTheme.warn
        case .error: return Color(hex: 0xFF8695)
        case .idle: return Color(hex: 0xC8DAEC)
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(fg).frame(width: 7, height: 7)
            Text(text).font(.system(size: 11, weight: .bold))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .foregroundColor(fg)
        .background(bg)
        .clipShape(Capsule())
        .overlay(Capsule().stroke(fg.opacity(0.38), lineWidth: 1))
    }
}
