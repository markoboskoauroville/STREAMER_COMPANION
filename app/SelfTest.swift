// --selftest <file.ts>: the engine end to end without any device (run by the GitHub workflow and on the Mac):
// a moving test picture (NV12) and a 440 Hz tone go through the real Engine (FIFOs, ffmpeg, H.264 + AAC) into an MPEG-TS
// file for 4 s; the file must hold one H.264 and one AAC stream, the sound must not be silent, and the engine must have SRT.
import Foundation
import CoreVideo

enum SelfTest {
    static func say(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }

    static func run(out: String) -> Bool {
        guard let ff = Engine.ffmpeg else { say("FAIL: no ffmpeg in the app"); return false }
        let protos = shell(ff, ["-hide_banner", "-protocols"])
        guard protos.contains("srt") else { say("FAIL: the engine has no SRT"); return false }
        say("engine: \(ff) (srt ok)")
        let w = 1280, h = 720
        let frames = LatestFrame()
        let engine = Engine(video: frames)
        var final: Engine.State = .idle
        engine.onState = { s in final = s; say("state: \(s)") }
        try? FileManager.default.removeItem(atPath: out)
        engine.start(target: out, secret: "", w: w, h: h, fps: 30, vkbps: 2500)
        // the picture: a bar moving across grey; the sound: a 440 Hz tone at -12 dBFS
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                           kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h] as CFDictionary, &pool)
        let t0 = Date(); var phase = 0.0; var i = 0
        let n = 480
        var l = [Float](repeating: 0, count: n), r = [Float](repeating: 0, count: n)
        while Date().timeIntervalSince(t0) < 4 {
            var pb: CVPixelBuffer?
            if let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) == kCVReturnSuccess, let pb {
                CVPixelBufferLockBaseAddress(pb, [])
                let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self), bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
                let x0 = (i * 8) % w
                for row in 0..<h { for col in 0..<w { y[row * bpr + col] = (col >= x0 && col < x0 + 80) ? 235 : 110 } }
                let uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!; memset(uv, 128, CVPixelBufferGetBytesPerRowOfPlane(pb, 1) * h / 2)
                CVPixelBufferUnlockBaseAddress(pb, [])
                frames.put(pb)
            }
            for k in 0..<n { let v = Float(sin(phase) * 0.25); l[k] = v; r[k] = v; phase += 2 * .pi * 440 / RATE }
            l.withUnsafeBufferPointer { a in r.withUnsafeBufferPointer { b in engine.sound.write(a.baseAddress!, b.baseAddress!, n) } }
            i += 1
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        engine.stop()
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        if case .failed(let m) = final { say("FAIL: engine: \(m)"); return false }
        let info = shell(ff, ["-hide_banner", "-i", out, "-af", "volumedetect", "-f", "null", "-"])
        let hasV = info.contains("Video: h264"), hasA = info.contains("Audio: aac")
        let maxVol = info.components(separatedBy: "\n").first { $0.contains("max_volume") } ?? "max_volume: ?"
        let size = (try? FileManager.default.attributesOfItem(atPath: out)[.size] as? Int) ?? 0
        say("file: \(size) bytes, h264: \(hasV), aac: \(hasA), \(maxVol.components(separatedBy: "] ").last ?? maxVol)")
        let db = maxVol.range(of: "-?[0-9]+(\\.[0-9]+)?(?= dB)", options: .regularExpression).flatMap { Double(maxVol[$0]) } ?? -999
        // the frames in the file (a flat test picture compresses to very little, so the size says nothing)
        let fr = info.components(separatedBy: "frame=").last.flatMap { Int($0.trimmingCharacters(in: .whitespaces).prefix { $0.isNumber }) } ?? 0
        say("frames: \(fr)")
        say("ffmpeg says: " + String(info.replacingOccurrences(of: "\r", with: "\n").suffix(900)))
        let ok = hasV && hasA && size > 10_000 && fr >= 60 && db > -40
        say(ok ? "SELFTEST OK" : "SELFTEST FAILED")
        return ok
    }

    static func shell(_ exe: String, _ args: [String]) -> String {
        let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
        let o = Pipe(); p.standardOutput = o; p.standardError = o
        do { try p.run() } catch { return "" }
        let d = o.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        return String(data: d, encoding: .utf8) ?? ""
    }
}
