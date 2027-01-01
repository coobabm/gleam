import SwiftUI

// 工具页的配色，以及根视图按当前页面选配色的 page(_:phase:)。

extension Palette {
    static let atlas = Palette(deep: Color(hex: 0x040B18), mid: Color(hex: 0x0A3346), side: Color(hex: 0x1B1650),
                               glow: Color(hex: 0x22D3EE), accent: Color(hex: 0xA5F3FC))
    static let bulky = Palette(deep: Color(hex: 0x0B0F1E), mid: Color(hex: 0x3B2A6E), side: Color(hex: 0x0F3B4A),
                               glow: Color(hex: 0xA78BFA), accent: Color(hex: 0xDDD6FE))
    static let twins = Palette(deep: Color(hex: 0x160A18), mid: Color(hex: 0x6B1A4A), side: Color(hex: 0x1E1B4B),
                               glow: Color(hex: 0xF472B6), accent: Color(hex: 0xFBCFE8))
    /// 视频工程：放映灯的暖光落在夜蓝的影厅里。
    static let video = Palette(deep: Color(hex: 0x0D0A16), mid: Color(hex: 0x5A2436), side: Color(hex: 0x122A4E),
                               glow: Color(hex: 0xFF8A5C), accent: Color(hex: 0xFFD9BF))
    static let apps = Palette(deep: Color(hex: 0x0A0B1F), mid: Color(hex: 0x2E2A78), side: Color(hex: 0x3A1650),
                              glow: Color(hex: 0x818CF8), accent: Color(hex: 0xC7D2FE))
    /// 「应用与残留 › 无主残留」：沿用 apps，光换成琥珀色。
    static let orphans = Palette(deep: Color(hex: 0x0A0B1F), mid: Color(hex: 0x2E2A78), side: Color(hex: 0x3A1650),
                                 glow: Color(hex: 0xFBBF24), accent: Color(hex: 0xFDE68A))
    static let startup = Palette(deep: Color(hex: 0x07130A), mid: Color(hex: 0x1F4A1A), side: Color(hex: 0x0E3340),
                                 glow: Color(hex: 0xA3E635), accent: Color(hex: 0xD9F99D))
}

enum ToolPalettes {
    /// 工具页的配色。
    static func palette(for page: ToolPage) -> Palette {
        switch page {
        case .atlas: return .atlas
        case .bulky: return .bulky
        case .twins: return .twins
        case .video: return .video
        case .apps: return .apps
        case .startup: return .startup
        }
    }

    /// 根视图的背景配色：工具页用自己的，其余仍按智能清理的阶段（Palette.for(phase)）。
    static func page(_ selection: SidebarItem, phase: Phase) -> Palette {
        if case .tool(let p) = selection { return palette(for: p) }
        return Palette.for(phase)
    }
}
