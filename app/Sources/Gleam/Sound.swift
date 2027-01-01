import AppKit
import AVFoundation

/// 界面音效。所有文件都放在 Contents/Resources/Sounds（44.1 kHz 立体声 WAV）。
enum Sfx: String, CaseIterable {
    case scanStart = "scan_start"
    case found
    case scanDone = "scan_done"
    case cleanStart = "clean_start"
    case fly
    case absorb
    case cleanDone = "clean_done"
    case sparkle
    case click
    // 下面五个给工具页（空间星图等）用
    case glideIn = "glide_in"
    case glideOut = "glide_out"
    case sink
    case tick
    case deny

    var volume: Float {
        switch self {
        case .found: return 0.7
        case .click: return 0.5
        case .fly: return 0.55
        case .absorb: return 0.7
        case .sparkle: return 0.6
        case .glideIn: return 0.7
        case .glideOut: return 0.6
        case .sink: return 0.75
        case .tick: return 0.25
        case .deny: return 0.5
        default: return 0.9
        }
    }
}

/// 用 AVAudioEngine 播放预先解码好的 PCM 缓冲。
///
/// 不用 AVAudioPlayer：它每次 `currentTime = 0` 都会在调用线程上重新 prime 音频队列，
/// 主线程会被卡住 7–10 ms，正好卡在动画打点的那一帧。这里的调度全部在一条后台串行队列上完成，
/// 主线程只负责把请求丢过去。
///
/// 每个音都排在一个确定的时刻开始（和动画用同一个时钟，CACurrentMediaTime），不是“尽快”：
/// - “尽快”会落在下一个渲染周期，实测离调用 12–23 毫秒不等；排好时刻后每次都一样。
/// - 排得太近时，系统不会往后推，而是把声音的开头切掉（正好切掉打点）。所以至少提前 `lead`。
/// 引擎停着时第一声要等硬件醒来。所以应用到前台、鼠标或键盘一动就先把它叫醒（见 followApp），安静 10 秒后再暂停。
/// 播放节点一直保持播放状态，暂停的只有引擎：以前暂停时连节点一起停，下一声实测要晚五六十到八十毫秒；
/// 现在只比平时晚几毫秒。没有声音时节点几乎不占 CPU。
final class Sound: @unchecked Sendable {
    static let shared = Sound()
    static let enabledKey = "soundEnabled"

    /// GLEAM_SFX_LOG：每个音打印一行，时刻都是 CACurrentMediaTime 的秒数：
    /// `sfx absorb t_call=… queue_ms=… cold=0 start_ms=0.0 lead_ms=… latency_ms=… heard=… late_ms=0.0 margin_ms=… stolen=0`
    /// - heard 是耳朵听到第一个采样的时刻：排定的开始时刻 + 输出延迟。引擎还没醒时没法排定，写 nan；
    /// - late_ms 是比要求的时刻晚了多少；margin_ms 是排好时离开始还有多久，小于 lead_ms 就可能被切掉开头；
    /// - stolen=1 表示挤掉了还没放完的上一个音（8 个节点轮流用，正常不会发生）。
    /// `played` 行来自系统的“放完了”回调，只能粗略对照：回调本身会晚几毫秒到几十毫秒。
    /// 画面的打点是 `hit` 行（见 FrameMonitor.hit）。拿声音和画面比时，容差不要小于一个 IO 缓冲加一帧（约 20 毫秒）。
    static let logging = ProcessInfo.processInfo.environment["GLEAM_SFX_LOG"] != nil

    private let queue = DispatchQueue(label: "dev.gleam.sound", qos: .userInteractive)

    // 下面的状态只在 queue 上读写。
    private let engine = AVAudioEngine()
    private var nodes: [AVAudioPlayerNode] = []
    /// 每个节点上排着的那个音从什么时候放到什么时候。
    private var slots: [(start: Double, end: Double)] = []
    private var next = 0
    private var buffers: [Sfx: AVAudioPCMBuffer] = [:]
    /// 设置里的音效开关。关着时引擎不准备、音频也不解码。
    private var isOn = false
    /// 应用在前台。只有这时才提前叫醒引擎。后台测试时应用永远不会到前台，当作一直在。
    private var active = TestMode.on
    private var idlePause: DispatchWorkItem?
    /// 引擎这次是什么时候启动的。刚启动的一小段时间里设备还没真正开始走，不能排定时刻。
    private var startedAt = 0.0
    /// 至少提前多久排才不会被切掉开头：两个 IO 缓冲 + 设备的安全余量（内置扬声器约 25 毫秒）。
    private var lead = 0.025
    /// 从渲染到耳朵听见：内置扬声器约 1.5 毫秒，蓝牙耳机会有一两百毫秒。
    private var latency = 0.0

    private init() {
        UserDefaults.standard.register(defaults: [Sound.enabledKey: true, Haptics.enabledKey: true])
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil,
                                               queue: nil) { [weak self] _ in
            self?.queue.async { self?.syncSetting() }
        }
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                               queue: nil) { [weak self] _ in
            // 输出设备变了（插拔耳机等），引擎会自己停下。应用在前台就马上重新启动，下一声不用等新设备醒来。
            self?.queue.async { self?.deviceChanged() }
        }
        queue.async { self.syncSetting() }
    }

    // MARK: 对外

    /// 启动时调用一次，在后台解码音频、准备引擎。
    static func warmUp() { _ = shared }

    /// 播放一个音。
    /// - at: 要在哪一刻听到它（CACurrentMediaTime 的秒数），会减去输出延迟。动画的落点提前知道时用这个，
    ///   声音不受主线程卡顿影响。来不及就尽快放。不给就是马上放。
    /// - after: 在上面的基础上再晚多少秒。
    static func play(_ sfx: Sfx, volume: Float = 1, at moment: Double? = nil, after delay: Double = 0) {
        guard UserDefaults.standard.bool(forKey: enabledKey) else { return }
        let s = shared
        let call = CACurrentMediaTime()
        s.queue.async { s.start(sfx, volume: volume, call: call, moment: moment, delay: delay) }
    }

    /// 取消已经排好、还没开始放的音（清理中途按了停止时）。马上就要放的来不及取消，照常放完。
    /// - thenPlay: 同时要响的那一声。取消一个节点要等它停下再重新播放，每个七八毫秒，所以这一声先排好，再去取消；
    ///   要取消哪些在排它之前就定下来，免得把它自己也取消了。
    static func cancelPending(thenPlay sfx: Sfx? = nil) {
        let s = shared
        let call = CACurrentMediaTime()
        s.queue.async {
            let doomed = s.pendingNodes()
            if let sfx { s.start(sfx, volume: 1, call: call, moment: nil, delay: 0) }
            s.cancel(doomed)
        }
    }

    /// 接下来可能要出声：引擎停着就先启动，10 秒内没有声音再停。
    static func prewarm() {
        let s = shared
        s.queue.async {
            guard s.isOn, s.active else { return }
            s.wakeAll("prewarm")
        }
    }

    /// 跟着应用走：到前台、鼠标或键盘有动作时提前叫醒引擎。在 applicationWillFinishLaunching 里调用。
    /// 用一个本地事件监听代替给每个按钮挂 onHover：点击之前鼠标总要先动，键盘操作也能照顾到。
    @MainActor
    static func followApp() {
        let nc = NotificationCenter.default
        for (name, on) in [(NSApplication.didBecomeActiveNotification, true),
                           (NSApplication.didResignActiveNotification, false)] {
            nc.addObserver(forName: name, object: nil, queue: nil) { _ in
                shared.queue.async { shared.active = on || TestMode.on }
                if on { prewarm() }
            }
        }
        var last = -10.0
        NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .mouseEntered, .leftMouseDown, .keyDown]) { event in
            // 鼠标移动每秒上百次，2 秒内只叫一次
            if event.timestamp - last > 2 {
                last = event.timestamp
                prewarm()
            }
            return event
        }
    }

    // MARK: 引擎（都在 queue 上）

    /// 按设置里的开关打开或关掉。关掉时正在放的、排着的音都立刻停，音频硬件也放开。
    private func syncSetting() {
        let on = UserDefaults.standard.bool(forKey: Sound.enabledKey)
        guard on != isOn else { return }
        isOn = on
        if on {
            if nodes.isEmpty { load() }
            guard !nodes.isEmpty else { return }
            engine.prepare()
            log("engine prepare")
            // 排在后面做：刚打开音效时那声“嗒”已经在排队了，让它先响
            if active { queue.async { self.wakeAll("enabled") } }
        } else {
            idlePause?.cancel()
            silence()
            engine.stop()
            log(String(format: "engine stop t=%.6f", CACurrentMediaTime()))
        }
    }

    private func load() {
        // 所有节点都用这一种格式。文件不一样（单声道、48 kHz）时在这里转好：
        // 声道数对不上时排进节点会出错，采样率对不上时会变调。
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2) else { return }
        for sfx in Sfx.allCases {
            guard let url = Sound.url(for: sfx),
                  let file = try? AVAudioFile(forReading: url),
                  let raw = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                             frameCapacity: AVAudioFrameCount(file.length)),
                  (try? file.read(into: raw)) != nil else {
                log("load \(sfx.rawValue) failed")
                continue
            }
            guard let buf = Sound.convert(raw, to: format) else {
                log("load \(sfx.rawValue) format mismatch \(raw.format)")
                continue
            }
            buffers[sfx] = buf
            log("load \(sfx.rawValue) \(buf.format.channelCount) ch \(Int(buf.format.sampleRate)) Hz \(buf.frameLength) frames"
                + (buf === raw ? "" : " (from \(raw.format.channelCount) ch \(Int(raw.format.sampleRate)) Hz)"))
        }
        guard !buffers.isEmpty else { return }
        // 8 个播放节点轮流用，连续的“啵”可以叠在一起。
        for _ in 0..<8 {
            let node = AVAudioPlayerNode()
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            nodes.append(node)
        }
        slots = Array(repeating: (0, 0), count: nodes.count)
        if TestMode.on { engine.mainMixerNode.outputVolume = 0 }
    }

    private static func convert(_ src: AVAudioPCMBuffer, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        if src.format == format { return src }
        let ratio = format.sampleRate / src.format.sampleRate
        guard let converter = AVAudioConverter(from: src.format, to: format),
              let out = AVAudioPCMBuffer(pcmFormat: format,
                                         frameCapacity: AVAudioFrameCount(Double(src.frameLength) * ratio) + 64)
        else { return nil }
        // 单声道：左右都放同一路
        if src.format.channelCount == 1 { converter.channelMap = [0, 0] }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            status.pointee = fed ? .endOfStream : .haveData
            defer { fed = true }
            return fed ? nil : src
        }
        return error == nil && out.frameLength > 0 ? out : nil
    }

    private static func url(for sfx: Sfx) -> URL? {
        if let u = Bundle.main.url(forResource: sfx.rawValue, withExtension: "wav", subdirectory: "Sounds") {
            return u
        }
        #if DEBUG
        // `swift run` 时没有 .app，回到源码目录里找。只在调试版里有：#filePath 会把编译机器上的路径写进程序。
        let dev = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Sounds/\(sfx.rawValue).wav")
        return FileManager.default.fileExists(atPath: dev.path) ? dev : nil
        #else
        return nil
        #endif
    }

    /// 引擎停着就启动它，并且重新计时 10 秒。启动失败（没有输出设备）时返回 false。
    private func wake(_ why: String) -> Bool {
        if !engine.isRunning {
            let t = CACurrentMediaTime()
            do { try engine.start() } catch { return false }
            measureDevice()
            startedAt = CACurrentMediaTime()
            log(String(format: "engine start (%@) t=%.6f ms=%.1f lead_ms=%.1f latency_ms=%.2f",
                       why, startedAt, (startedAt - t) * 1000, lead * 1000, latency * 1000))
            for (k, i) in nodes.indices.filter({ nodes[$0].isPlaying }).enumerated() {
                refresh(i, after: 0.15 + Double(k) * 0.03)
            }
        }
        // 安静 10 秒后暂停引擎，不让音频硬件一直开着耗电。节点不停（见类型说明）。
        idlePause?.cancel()
        let pause = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.engine.pause()
            self.log(String(format: "engine pause t=%.6f", CACurrentMediaTime()))
        }
        idlePause = pause
        queue.asyncAfter(deadline: .now() + 10, execute: pause)
        return true
    }

    /// 叫醒引擎，并让停着的节点都进入播放状态。每个节点的 play() 要等一个渲染周期（约 10 毫秒），
    /// 8 个加起来八九十毫秒，所以要赶在出声之前做好。
    private func wakeAll(_ why: String) {
        // 一个音也没读到（直接跑二进制、没有 .app）：没有接任何节点的引擎一启动就会抛异常
        guard !nodes.isEmpty, wake(why) else { return }
        for node in nodes where !node.isPlaying { node.play() }
    }

    /// 引擎暂停后重新启动时，稍后把一直播放着的节点挨个重新播放一遍。
    /// 暂停期间引擎可能被系统整个停掉过（睡眠、音频服务重启），不一定有通知；这时节点说自己在播放，其实不出声，
    /// 而且查不出来。一次只做一个（十几毫秒），中间留空，不挡住要放的音；正放着音的等它放完。
    private func refresh(_ i: Int, after delay: Double) {
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.engine.isRunning, self.nodes[i].isPlaying else { return }
            let busy = self.slots[i].end - CACurrentMediaTime()
            if busy > 0 {
                self.refresh(i, after: busy + 0.05)
            } else {
                self.nodes[i].stop()
                self.nodes[i].play()
            }
        }
    }

    /// 停掉所有节点，连同排着的音。引擎被停掉（不是暂停）后一定要这样做：节点还说自己在播放，其实已经不出声了。
    private func silence() {
        nodes.forEach { $0.stop() }
        for i in slots.indices { slots[i] = (0, 0) }
    }

    private func deviceChanged() {
        silence()
        let restart = isOn && active && !nodes.isEmpty
        log(String(format: "config change t=%.6f restart=%d", CACurrentMediaTime(), restart ? 1 : 0))
        if restart { wakeAll("config change") }
    }

    /// 问当前输出设备：一次渲染多少帧、要多少安全余量、延迟多大。
    private func measureDevice() {
        let output = engine.outputNode
        latency = output.presentationLatency
        let rate = output.outputFormat(forBus: 0).sampleRate
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard rate > 0, let unit = output.audioUnit,
              AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                   &device, &size) == noErr else {
            lead = 0.03
            return
        }
        func frames(_ selector: AudioObjectPropertySelector, _ fallback: UInt32) -> Double {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioDevicePropertyScopeOutput,
                                                     mElement: kAudioObjectPropertyElementMain)
            var value = UInt32(0)
            var size = UInt32(MemoryLayout<UInt32>.size)
            return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr
                ? Double(value) : Double(fallback)
        }
        // 多留 2 毫秒：排的那一刻到渲染线程真正看到它，中间还有一点时间
        lead = (2 * frames(kAudioDevicePropertyBufferFrameSize, 512)
                + frames(kAudioDevicePropertySafetyOffset, 128)) / rate + 0.002
    }

    // MARK: 排音（都在 queue 上）

    private func start(_ sfx: Sfx, volume: Float, call: Double, moment: Double?, delay: Double) {
        let queued = CACurrentMediaTime()
        // 排队期间开关可能刚被关掉
        syncSetting()
        guard isOn, let buf = buffers[sfx], !nodes.isEmpty else { return }
        let cold = !engine.isRunning
        guard wake(sfx.rawValue) else { return }

        let now = CACurrentMediaTime()
        let duration = Double(buf.frameLength) / buf.format.sampleRate
        // 马上放的音也固定在“调用之后 lead + 1.5 毫秒”，不受排队快慢影响；
        // 线程来得太晚时往后推，不让开头被切掉。
        let wanted = (moment.map { $0 - latency } ?? call + lead + 0.0015) + delay
        let start = max(wanted, now + lead)
        let i = next % nodes.count
        next += 1
        let node = nodes[i]
        // 引擎刚启动：设备大约 50 毫秒后才开始走，这之前排定的时刻会被切掉开头；节点停着时也一样。只能尽快放。
        let settled = node.isPlaying && start - startedAt > 0.1
        let stolen = slots[i].end > (settled ? start : now)
        slots[i] = (start, start + duration)
        node.volume = sfx.volume * volume
        let when = settled ? AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: start)) : nil

        // 停着的节点（换设备、重新打开音效之后）：这一声的节点先走，其余的随后补上，不让这一声等它们
        defer {
            if !node.isPlaying {
                node.play()
                wakeAll(sfx.rawValue)
            }
        }
        guard Sound.logging else {
            node.scheduleBuffer(buf, at: when, options: .interrupts, completionHandler: nil)
            return
        }
        node.scheduleBuffer(buf, at: when, options: .interrupts, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            self?.log(String(format: "played %@ t_call=%.6f heard~%.6f", sfx.rawValue, call, CACurrentMediaTime() - duration))
        }
        log(String(format: "sfx %@ t_call=%.6f queue_ms=%.2f cold=%d start_ms=%.1f lead_ms=%.1f latency_ms=%.2f "
                       + "heard=%.6f late_ms=%.2f margin_ms=%.1f stolen=%d",
                   sfx.rawValue, call, (queued - call) * 1000, cold ? 1 : 0, cold ? (now - queued) * 1000 : 0,
                   lead * 1000, latency * 1000, settled ? start + latency : .nan, (start - wanted) * 1000,
                   (start - CACurrentMediaTime()) * 1000, stolen ? 1 : 0))
    }

    /// 排着还没开始放的音在哪些节点上。马上要放的不算：渲染线程可能已经取走一部分，这时停会留下半截爆音。
    private func pendingNodes() -> [Int] {
        guard engine.isRunning else { return [] }
        let soon = CACurrentMediaTime() + lead
        return nodes.indices.filter { slots[$0].start > soon }
    }

    /// 节点轮流用，排着的最多两声，新的一声总是落在最久没用的节点上，所以 pendingNodes 之后排的音不会在这里面。
    private func cancel(_ indices: [Int]) {
        for i in indices {
            nodes[i].stop()
            nodes[i].play()
            slots[i] = (0, 0)
            log("cancel node \(i)")
        }
    }

    /// 任何线程都能调。
    private func log(_ line: @autoclosure () -> String) {
        guard Sound.logging else { return }
        FileHandle.standardError.write(Data((line() + "\n").utf8))
    }
}

enum Haptics {
    static let enabledKey = "hapticsEnabled"

    @MainActor
    static func tap(_ pattern: NSHapticFeedbackManager.FeedbackPattern = .levelChange) {
        guard !TestMode.on, UserDefaults.standard.bool(forKey: enabledKey) else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now)
    }
}
