import Metal
import SwiftUI
import XCTest
@testable import Gleam

/// 省主线程的几样东西自己对不对。真的省了多少要有窗口才量得到，在应用里自检（selftest:frames）。
@MainActor
final class SpeedTests: XCTestCase {
    override class func setUp() { setenv("GLEAM_BACKGROUND", "1", 1) }

    /// 只登记在这个进程的默认值里，不写进磁盘；用户自己设过的话听用户的。
    func testPrefetchIsOnlyRegistered() {
        ScrollPrefetch.turnOff()
        XCTAssertFalse(UserDefaults.standard.bool(forKey: ScrollPrefetch.key))
        XCTAssertNotNil(UserDefaults.standard.volatileDomain(forName: UserDefaults.registrationDomain)[ScrollPrefetch.key])
        let id = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
        XCTAssertNil(UserDefaults.standard.persistentDomain(forName: id)?[ScrollPrefetch.key])
    }

    /// 指针在标题栏那一条上时不按住窗口：正要拖它。
    func testPointerOnTheTitleBar() {
        let w = CGRect(x: 100, y: 100, width: 1100, height: 740)
        XCTAssertTrue(WindowCalm.aims(CGPoint(x: 600, y: 830), at: w))
        XCTAssertFalse(WindowCalm.aims(CGPoint(x: 600, y: 780), at: w), "页面里")
        XCTAssertFalse(WindowCalm.aims(CGPoint(x: 600, y: 850), at: w), "窗口外面")
        XCTAssertFalse(WindowCalm.aims(CGPoint(x: 90, y: 830), at: w), "窗口左边")
    }

    /// 第一屏的行依次进场，后面的和过了时间才建的直接就在。
    func testEntranceIsOnlyForTheFirstRows() throws {
        let e = Entrance(lasts: 600)
        XCTAssertEqual(try XCTUnwrap(e.delay(0, limit: 12, step: 0.03)), 0.02, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(e.delay(3, limit: 12, step: 0.03)), 0.11, accuracy: 1e-9)
        XCTAssertNil(e.delay(12, limit: 12, step: 0.03))
        XCTAssertNil(Entrance(lasts: 0).delay(0, limit: 12, step: 0.03), "滚回来重建的行不再演一遍")
    }

    /// 换配色走到一半又换：从屏幕上这一刻的颜色接着走，不跳到上一套的终点；走完就是新的那套。
    func testPaletteBlendContinuesFromWhatIsOnScreen() {
        func rgb(_ c: Color) -> [Float] { let r = c.resolve(in: EnvironmentValues()); return [r.red, r.green, r.blue] }
        func far(_ a: Palette, _ b: Palette) -> Float { zip(rgb(a.glow), rgb(b.glow)).map { abs($0 - $1) }.max() ?? 0 }
        let b = PaletteBlend(), t = Date()
        b.go(to: .scanning, at: t)
        let half = b.palette(at: t.addingTimeInterval(0.5))
        XCTAssertGreaterThan(far(half, .scanning), 0.01)
        b.go(to: .twins, at: t.addingTimeInterval(0.5))
        XCTAssertLessThan(far(b.palette(at: t.addingTimeInterval(0.5)), half), 0.01)
        XCTAssertLessThan(far(b.palette(at: t.addingTimeInterval(0.5 + PaletteBlend.duration)), .twins), 0.001)
        // 30 Hz 的每一步都很小：看不出是一格一格的
        var last = b.palette(at: t.addingTimeInterval(0.5)), step: Float = 0
        for i in 1...33 {
            let p = b.palette(at: t.addingTimeInterval(0.5 + Double(i) / 30))
            step = max(step, far(last, p)); last = p
        }
        XCTAssertLessThan(step, 0.06)
    }

    /// 组号由外面念：前面插进来一组时卡片不用重建，念的号还是对的。
    func testGroupNumberIsSpokenFromOutsideTheCard() throws {
        let json = #"{"len":100,"hash":"x","reclaimable":100,"files":[{"id":1,"path":"/h/a"},{"id":2,"path":"/h/b"}]}"#
        let g = try XCTUnwrap(TwinGroup(ToolJSON.decoder.decode(TwinWire.Group.self, from: Data(json.utf8)), now: Date()))
        XCTAssertTrue(TwinCardHost.summary(g, rank: 1).hasPrefix("第 1 组，"))
        XCTAssertTrue(TwinCardHost.summary(g, rank: 1234).hasPrefix("第 \(1234.formatted()) 组，"))
        XCTAssertTrue(TwinCardHost.summary(g, rank: 1).contains("份相同文件"))
    }

    /// 移走了几千项以后，问一万个路径在不在里面：名字带中文的、开头一样的邻居、更深的文件都要答对，还要快。
    func testCovering() {
        let c = Covering(["/h/影片", "/h/a", "/h/b/c"])
        XCTAssertTrue(c.covers("/h/影片") && c.covers("/h/影片/大片.mov") && c.covers("/h/a/x/y") && c.covers("/h/b/c"))
        XCTAssertFalse(c.covers("/h/影片集") || c.covers("/h/ab") || c.covers("/h/b") || c.covers("/h") || c.covers(""))
        XCTAssertFalse(Covering([]).covers("/h/a"))
        // 移走篮里数「套在别的里面的」：自己不算
        XCTAssertTrue(c.encloses("/h/影片/大片.mov") && c.encloses("/h/a/x/y"))
        XCTAssertFalse(c.encloses("/h/a") || c.encloses("/h/影片集") || c.encloses("/h"))
    }

    /// 要几下给几下，而且隔得一样匀；停了就不再来。60 Hz 和 120 Hz 的屏幕都对。
    func testMetronomeKeepsEveryRate() {
        for hz in [60.0, 120] {
            let m = Metronome()
            var at: [Double: [Int]] = [:]
            var frame = 0
            let beats = [10.0, 15, 30, .infinity].map { r in m.start(r) { _ in at[r, default: []].append(frame) } }
            for i in 0..<Int(hz) * 4 {
                frame = i
                m.frame(at: 1000 + Double(i) / hz, lasting: 1 / hz)
            }
            for r in [10.0, 15, 30] {
                let gaps = Set(zip(at[r]!, at[r]!.dropFirst()).map { $1 - $0 })
                XCTAssertEqual(gaps, [Int(hz / r)], "\(r) on \(hz)")
            }
            XCTAssertEqual(at[.infinity]?.count, Int(hz) * 4)
            beats.forEach(m.stop)
            let n = at.values.map(\.count)
            m.frame(at: 2000, lasting: 1 / hz)
            XCTAssertEqual(at.values.map(\.count), n)
        }
    }

    /// 视图没了，节拍也跟着没：启动时在屏幕外排过一遍的页面也一样（见 Prewarm）。留下一拍的话，屏幕就一直有人在叫。
    /// 窗口看不见时停掉，回来接着走。
    func testNoBeatOutlivesItsView() async throws {
        func beats() async -> [Double] {
            try? await Task.sleep(for: .milliseconds(100))
            return Metronome.shared.beats.map(\.rate).sorted()
        }
        let clock = MotionClock()
        func page() -> NSHostingView<some View> {
            let host = NSHostingView(rootView: ZStack {
                AuroraBackground(palette: .idle)
                OrbView(phase: .idle, palette: .idle, progress: 0, size: 100, burst: 0, gulp: 0, charge: 0) { EmptyView() }
            }.environment(clock).frame(width: 300, height: 200))
            host.frame = CGRect(x: 0, y: 0, width: 300, height: 200)
            host.layoutSubtreeIfNeeded()
            return host
        }
        var host: NSView? = page()
        let running = await beats()
        XCTAssertEqual(running, [30, 60])
        clock.setVisible(false)
        host?.layoutSubtreeIfNeeded()
        let hidden = await beats()
        XCTAssertEqual(hidden, [])
        clock.setVisible(true)
        host?.layoutSubtreeIfNeeded()
        let back = await beats()
        XCTAssertFalse(back.isEmpty)
        host = nil
        Prewarm.run()
        let after = await beats()
        XCTAssertEqual(after, [])
    }

    /// 停稳的光球换成着色器来画（CalmOrb），要和 SwiftUI 画的一样，不然换手那一下看得出来。
    /// 颜色、形状、转的方向错了都会查出来；虚线淡一点这样的小改动比不出来，还要看图。
    func testCalmOrbLooksLikeTheOrb() async throws {
        let ready = await OrbPainter.prepared.value
        guard let painter = ready else { throw XCTSkip("no Metal here") }
        // 窗口看不见时动画停在这一刻，两边画的是同一刻；不是 0 秒，转的方向和快慢也比到了
        let clock = MotionClock()
        clock.setVisible(false)
        let t = clock.time(.now)
        for (phase, palette) in [(Phase.idle, Palette.idle), (.results, .results), (.done, .done), (.idle, .video)] {
            let size = 160.0, side = Int(size * 2.1) * 2
            let r = ImageRenderer(content: OrbView(phase: phase, palette: palette, progress: 0, size: size, burst: 0, gulp: 0, charge: 0) { EmptyView() }
                .environment(clock)
                .frame(width: size * 2.1, height: size * 2.1).background(Color.black))
            r.scale = 2
            let old = try pixels(XCTUnwrap(r.cgImage), side)
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: OrbPainter.format, width: side, height: side, mipmapped: false)
            d.usage = .renderTarget
            d.storageMode = .shared
            let texture = try XCTUnwrap(painter.device.makeTexture(descriptor: d))
            let buffer = try XCTUnwrap(painter.encode(.init(OrbLook(phase: phase, palette: palette, size: size)), t, scale: 2, into: texture))
            buffer.commit()
            await buffer.completed()
            var new = [UInt8](repeating: 0, count: side * side * 4)
            texture.getBytes(&new, bytesPerRow: side * 4, from: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0)
            var sum = 0, far = 0
            for i in stride(from: 0, to: new.count, by: 4) {
                let off = (0..<3).map { abs(Int(new[i + $0]) - Int(old[i + $0])) }.max()!
                sum += off
                if off > 12 { far += 1 }
            }
            let mean = Double(sum) / Double(side * side), share = Double(far) / Double(side * side)
            XCTAssertLessThan(mean, 1, "\(phase)")
            XCTAssertLessThan(share, phase == .done ? 0.015 : 0.006, "\(phase)") // 粒子和细线的边上，两边的抗锯齿差一点
            XCTAssertGreaterThan(new.max() ?? 0, 100)
        }
    }

    /// 铺在黑底上的 BGRA，sRGB。
    private func pixels(_ image: CGImage, _ side: Int) throws -> [UInt8] {
        var out = [UInt8](repeating: 0, count: side * side * 4)
        let ctx = try XCTUnwrap(CGContext(data: &out, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        return out
    }
}
