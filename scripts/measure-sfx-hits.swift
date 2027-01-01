#!/usr/bin/env swift
// 实测每个界面音效的「打点」：响度最高的那一刻离文件开头多少秒。
//
//   swift scripts/measure-sfx-hits.swift [app/Resources/Sounds] [--swift]
//
// 做法：把各声道混成单声道，用 5 ms 的窗口、1 ms 的步长算短时 RMS，取最大的那个窗口的中心作为打点。
// 同时打印起音（第一次超过峰值 −20 dB）、可闻结束（最后一次超过峰值 −40 dB）和峰值电平，方便挑素材。
// 加 --swift 时，额外打印一段可以直接贴进 Tools/Shared/SfxTiming.swift 的 switch。
import AVFoundation
import Foundation

struct Hit {
    let name: String
    let duration: Double
    let onset: Double
    let hit: Double
    let end: Double
    let peakDB: Double
}

func measure(_ url: URL) -> Hit? {
    guard let file = try? AVAudioFile(forReading: url),
          let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
          (try? file.read(into: buf)) != nil,
          let data = buf.floatChannelData else { return nil }
    let n = Int(buf.frameLength)
    let channels = Int(buf.format.channelCount)
    let rate = buf.format.sampleRate
    guard n > 0 else { return nil }
    var mono = [Float](repeating: 0, count: n)
    for c in 0..<channels {
        let ch = data[c]
        for i in 0..<n { mono[i] += ch[i] / Float(channels) }
    }
    let win = max(1, Int(rate * 0.005))
    let hop = max(1, Int(rate * 0.001))
    var best = -1.0
    var bestAt = 0
    var env: [(Int, Double)] = []
    var start = 0
    while start < n {
        let end = min(n, start + win)
        var sum = 0.0
        for i in start..<end { sum += Double(mono[i] * mono[i]) }
        let rms = (sum / Double(end - start)).squareRoot()
        env.append((start, rms))
        if rms > best { best = rms; bestAt = start }
        start += hop
    }
    let peak = mono.reduce(Float(0)) { max($0, abs($1)) }
    let onsetFrame = env.first { $0.1 >= best * 0.1 }?.0 ?? 0
    let endFrame = env.last { $0.1 >= best * 0.01 }.map { $0.0 + win } ?? n
    return Hit(name: url.deletingPathExtension().lastPathComponent,
               duration: Double(n) / rate,
               onset: Double(onsetFrame) / rate,
               hit: (Double(bestAt) + Double(win) / 2) / rate,
               end: Double(min(endFrame, n)) / rate,
               peakDB: peak > 0 ? 20 * log10(Double(peak)) : -120)
}

let args = CommandLine.arguments.dropFirst()
let emitSwift = args.contains("--swift")
let dirArg = args.first { !$0.hasPrefix("--") }
let scriptDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
let dir = dirArg.map { URL(fileURLWithPath: $0) }
    ?? scriptDir.deletingLastPathComponent().appendingPathComponent("app/Resources/Sounds")
let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
    .filter { $0.pathExtension.lowercased() == "wav" }
    .sorted { $0.lastPathComponent < $1.lastPathComponent }
guard !files.isEmpty else {
    FileHandle.standardError.write(Data("没有找到 WAV：\(dir.path)\n".utf8))
    exit(1)
}
let hits = files.compactMap(measure)
print("file              dur     onset   hit     end     peak")
for h in hits {
    let name = h.name.padding(toLength: max(16, h.name.count), withPad: " ", startingAt: 0)
    print(name + String(format: "  %.3f s  %.3f s  %.3f s  %.3f s  %5.1f dBFS",
                        h.duration, h.onset, h.hit, h.end, h.peakDB))
}
if emitSwift {
    // 文件名 → Sfx 的 case 名（snake_case 转 camelCase）
    func caseName(_ file: String) -> String {
        let parts = file.split(separator: "_").map(String.init)
        return parts.enumerated().map { $0.offset == 0 ? $0.element : $0.element.capitalized }.joined()
    }
    print("\n        switch self {")
    for h in hits {
        print(String(format: "        case .%@: return %.3f", caseName(h.name) as NSString, h.hit))
    }
    print("        }")
}
