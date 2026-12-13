// The engine: the bundled ffmpeg (LGPL, with SRT) reads raw NV12 pictures and Float32 stereo sound from two FIFOs, made
// at a steady pace here (a picture every 1/fps s, the newest one, repeated when nothing new came; sound every 10 ms, silence
// when the input gives none), so both run on the Mac's clock and stay together. It encodes H.264 (VideoToolbox) + AAC and
// sends MPEG-TS by SRT to the relay. The publish key is only inside the SRT address given to ffmpeg; every text from ffmpeg
// is cleaned of it before it is shown.
import Foundation
import CoreVideo
import os

struct EngineStats { var frames = 0; var fps = 0.0; var kbps = 0.0; var dropped = 0; var late = 0; var seconds = 0.0; var speed = "" }

final class Engine {
    enum State: Equatable { case idle, starting, live, retrying(String), failed(String) }
    var onState: ((State) -> Void)?
    var onStats: ((EngineStats) -> Void)?
    let video: LatestFrame
    let sound = Ring(seconds: 2)
    private(set) var state: State = .idle { didSet { let s = state; DispatchQueue.main.async { self.onState?(s) } } }
    private var proc: Process?
    private var wanted = false
    private var gen = 0
    private var dir: URL?
    private var secret = ""
    private var target = ""
    private var w = 1920, h = 1080, fps = 30, vkbps = 5000, akbps = 160
    private var stats = EngineStats()
    private var lock = os_unfair_lock()
    private var late = 0
    private var videoT0: Double = 0   // when the first picture went in: the sound starts on the same clock (no A/V offset)

    init(video: LatestFrame) { self.video = video }

    static var ffmpeg: String? {
        if let p = Bundle.main.path(forResource: "ffmpeg", ofType: nil), FileManager.default.isExecutableFile(atPath: p) { return p }
        return nil
    }

    /// target: an srt:// address (live) or a file path (the self-test); secret: the part to hide in every message
    func start(target: String, secret: String, w: Int, h: Int, fps: Int, vkbps: Int, akbps: Int = 160) {
        stop()
        self.target = target; self.secret = secret; self.w = w; self.h = h; self.fps = fps; self.vkbps = vkbps; self.akbps = akbps
        wanted = true; launch()
    }

    func stop() {
        wanted = false; gen += 1
        if let p = proc, p.isRunning { p.terminate() }
        proc = nil
        if let d = dir { try? FileManager.default.removeItem(at: d) }
        dir = nil
        if state != .idle { state = .idle }
    }

    func clean(_ s: String) -> String { secret.isEmpty ? s : s.replacingOccurrences(of: secret, with: "•••") }

    private func launch() {
        guard wanted else { return }
        guard let ff = Self.ffmpeg else { state = .failed("The engine (ffmpeg) is missing from the app."); return }
        gen += 1; let my = gen
        state = .starting
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("sc-\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        let vf = d.appendingPathComponent("v.fifo").path, af = d.appendingPathComponent("a.fifo").path
        guard mkfifo(vf, 0o600) == 0, mkfifo(af, 0o600) == 0 else { state = .failed("Could not make the pipes."); return }
        dir = d
        let live = target.hasPrefix("srt://")
        var args = ["-hide_banner", "-nostdin", "-loglevel", "error", "-nostats", "-progress", "pipe:1",
                    "-f", "rawvideo", "-pix_fmt", "nv12", "-video_size", "\(w)x\(h)", "-framerate", "\(fps)", "-thread_queue_size", "64", "-i", vf,
                    "-f", "f32le", "-ar", "48000", "-ac", "2", "-thread_queue_size", "1024", "-i", af,
                    "-map", "0:v", "-map", "1:a",
                    "-c:v", "h264_videotoolbox", "-b:v", "\(vkbps)k", "-maxrate", "\(vkbps * 11 / 10)k", "-bufsize", "\(vkbps * 2)k",
                    "-profile:v", "high", "-g", "\(fps * 2)", "-realtime", "1", "-allow_sw", "1",
                    "-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709",
                    "-c:a", "aac", "-b:a", "\(akbps)k", "-ar", "48000", "-ac", "2",
                    "-f", "mpegts", "-mpegts_flags", "resend_headers"]
        if live { args.append(target) } else { args += ["-y", target] }
        let p = Process(); p.executableURL = URL(fileURLWithPath: ff); p.arguments = args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
        var lastErr = ""
        err.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard !data.isEmpty, let self, let s = String(data: data, encoding: .utf8) else { return }
            let line = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty { lastErr = self.clean(line).components(separatedBy: "\n").last ?? "" }
        }
        var partial = ""
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard !data.isEmpty, let self, let s = String(data: data, encoding: .utf8) else { return }
            partial += s
            while let r = partial.range(of: "\n") {
                let line = String(partial[..<r.lowerBound]); partial.removeSubrange(..<r.upperBound)
                self.progress(line, my)
            }
        }
        p.terminationHandler = { [weak self] pr in
            guard let self else { return }
            out.fileHandleForReading.readabilityHandler = nil; err.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.async {
                guard my == self.gen else { return }
                if self.wanted && live {
                    self.state = .retrying(lastErr.isEmpty ? "The connection ended (\(pr.terminationStatus))." : lastErr)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if my == self.gen { self.launch() } }
                } else if self.wanted {
                    self.wanted = false
                    self.state = pr.terminationStatus == 0 ? .idle : .failed(lastErr)
                }
            }
        }
        do { try p.run() } catch { state = .failed("The engine would not start: \(error.localizedDescription)"); return }
        proc = p
        stats = EngineStats()
        late = 0; videoT0 = 0
        let v = video, fpsv = fps, ww = w, hh = h, ring = sound
        Thread.detachNewThread { [weak self] in self?.videoWriter(path: vf, gen: my, w: ww, h: hh, fps: fpsv, frames: v) }
        Thread.detachNewThread { [weak self] in self?.audioWriter(path: af, gen: my, ring: ring) }
    }

    private func progress(_ line: String, _ my: Int) {
        guard my == gen else { return }
        let kv = line.split(separator: "=", maxSplits: 1).map(String.init)
        guard kv.count == 2 else { return }
        switch kv[0] {
        case "frame": stats.frames = Int(kv[1]) ?? stats.frames
        case "fps": stats.fps = Double(kv[1]) ?? 0
        case "bitrate": stats.kbps = Double(kv[1].replacingOccurrences(of: "kbits/s", with: "")) ?? stats.kbps
        case "drop_frames": stats.dropped = Int(kv[1]) ?? stats.dropped
        case "out_time_us": stats.seconds = (Double(kv[1]) ?? 0) / 1e6
        case "speed": stats.speed = kv[1]
        case "progress":
            os_unfair_lock_lock(&lock); stats.late = late; os_unfair_lock_unlock(&lock)
            let s = stats
            DispatchQueue.main.async {
                guard my == self.gen else { return }
                if s.frames > 0 && self.state != .live { self.state = .live }
                self.onStats?(s)
            }
        default: break
        }
    }

    private func writeAll(_ fd: Int32, _ p: UnsafeRawPointer, _ n: Int) -> Bool {
        var off = 0
        while off < n { let r = Darwin.write(fd, p + off, n - off); if r <= 0 { if errno == EINTR { continue }; return false }; off += r }
        return true
    }

    private func videoWriter(path: String, gen my: Int, w: Int, h: Int, fps: Int, frames: LatestFrame) {
        let fd = open(path, O_WRONLY); guard fd >= 0 else { return }
        defer { close(fd) }
        os_unfair_lock_lock(&lock); videoT0 = CFAbsoluteTimeGetCurrent(); os_unfair_lock_unlock(&lock)
        let frameBytes = w * h * 3 / 2
        let black = UnsafeMutableRawPointer.allocate(byteCount: frameBytes, alignment: 16); defer { black.deallocate() }
        memset(black, 16, w * h); memset(black + w * h, 128, w * h / 2)
        let tight = UnsafeMutableRawPointer.allocate(byteCount: frameBytes, alignment: 16); defer { tight.deallocate() }
        let period = 1.0 / Double(fps)
        var next = videoT0
        while my == gen {
            var ok: Bool
            if let pb = frames.get(), CVPixelBufferGetWidth(pb) == w, CVPixelBufferGetHeight(pb) == h {
                CVPixelBufferLockBaseAddress(pb, .readOnly)
                for plane in 0..<2 {
                    let rows = plane == 0 ? h : h / 2
                    let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, plane)
                    guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, plane) else { continue }
                    let dst = tight + (plane == 0 ? 0 : w * h)
                    if bpr == w { memcpy(dst, base, w * rows) } else { for r in 0..<rows { memcpy(dst + r * w, base + r * bpr, w) } }
                }
                CVPixelBufferUnlockBaseAddress(pb, .readOnly)
                ok = writeAll(fd, tight, frameBytes)
            } else { ok = writeAll(fd, black, frameBytes) }
            if !ok { return }
            next += period
            let now = CFAbsoluteTimeGetCurrent()
            if next > now { Thread.sleep(forTimeInterval: next - now) }
            else if now - next > 0.5 { os_unfair_lock_lock(&lock); late += Int((now - next) / period); os_unfair_lock_unlock(&lock); next = now }
        }
    }

    private func audioWriter(path: String, gen my: Int, ring: Ring) {
        let fd = open(path, O_WRONLY); guard fd >= 0 else { return }
        defer { close(fd) }
        ring.clear()
        let chunk = 480   // 10 ms
        let buf = UnsafeMutablePointer<Float>.allocate(capacity: chunk * 2 * 8); defer { buf.deallocate() }
        // the sound's time 0 is the picture's time 0: the frames between the two openings go in as silence
        os_unfair_lock_lock(&lock); var t0 = videoT0; os_unfair_lock_unlock(&lock)
        if t0 == 0 || CFAbsoluteTimeGetCurrent() - t0 > 10 { t0 = CFAbsoluteTimeGetCurrent() }
        var written = 0
        while my == gen {
            let due = Int((CFAbsoluteTimeGetCurrent() - t0) * RATE) - written
            if due >= chunk {
                let n = min(due, chunk * 8)
                // keep the sound near real time: if the input runs ahead, drop the surplus
                if ring.frames > Int(RATE * 0.3) { ring.trim(to: Int(RATE * 0.1)) }
                ring.read(buf, n)
                if !writeAll(fd, buf, n * 8) { return }
                written += n
            } else { Thread.sleep(forTimeInterval: 0.005) }
        }
    }
}
