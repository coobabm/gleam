import AppKit
import Foundation

// 每个音效的「打点」：响度最高的那一刻离文件开头多少秒。
// 数值由 scripts/measure-sfx-hits.swift 实测（5 ms 窗口、1 ms 步长的短时 RMS 取最大），换了音频文件要重新量：
//   swift scripts/measure-sfx-hits.swift --swift
// 打点规则：每个动作「最快的那一帧」落在 hitOffset 上，然后用 expo-out（.hit）刹住。

extension Sfx {
    var hitOffset: Double {
        switch self {
        case .absorb: return 0.005
        case .cleanDone: return 0.070
        case .cleanStart: return 0.788
        case .click: return 0.002
        case .deny: return 0.005
        case .fly: return 0.039
        case .found: return 0.004
        case .glideIn: return 0.028
        case .glideOut: return 0.028
        case .scanDone: return 0.045
        case .scanStart: return 0.166
        case .sink: return 0.009
        case .sparkle: return 0.132
        case .tick: return 0.008
        }
    }
}

extension Sound {
    /// 让这个音效的打点落在 delay 秒之后（例如筹码 0.34 s 后撞上篮子：`play(.absorb, hittingIn: 0.34)`）。
    static func play(_ sfx: Sfx, volume: Float = 1, hittingIn delay: Double) {
        play(sfx, volume: volume, after: max(0, delay - sfx.hitOffset))
    }

    /// 声音从叫它到听见约 28 毫秒（要提前排好，见 Sound），画面从改状态到上屏约 15 到 25 毫秒：
    /// 画面多等这一点，两边才对得上。只按打点等的话，画面总是早十几毫秒。
    private static let pictureLead = 0.008

    /// 现在播放，并在打点那一刻（主线程）执行 action：动作的起步帧正好落在声音上。
    /// paint：这个动作的第一帧比平常多画多少秒（切到结果时要铺开半页），提前这么多动手。
    /// 是量出来的（GLEAM_SFX_LOG），版面变轻或变重了要重新量。
    @MainActor
    static func playThen(_ sfx: Sfx, volume: Float = 1, paint: Double = 0, _ action: @escaping @MainActor () -> Void) {
        play(sfx, volume: volume)
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, sfx.hitOffset + pictureLead - paint)) {
            MainActor.assumeIsolated {
                action()
                FrameMonitor.hit(sfx.rawValue)
            }
        }
    }

    /// 同上，等到打点那一刻再回来：接着改的画面正好落在声音上。
    @MainActor
    static func playToHit(_ sfx: Sfx, volume: Float = 1, paint: Double = 0) async {
        play(sfx, volume: volume)
        try? await Task.sleep(for: .seconds(max(0, sfx.hitOffset + pictureLead - paint)), tolerance: .zero)
        FrameMonitor.hit(sfx.rawValue)
    }
}
