// Sound: the input (a device through AVCaptureSession, or an app through ProcTap), a ring per reader (the engine and the
// listen output), the level meters, and the listen output (an AudioQueue on any output device, its own volume and mute).
import Foundation
import AVFoundation
import CoreAudio
import AudioToolbox
import os

let RATE = 48000.0

/// Interleaved stereo Float32 at 48 kHz, one writer, one reader, at most `cap` frames kept (the oldest dropped).
final class Ring {
    private var buf: [Float]
    private let cap: Int
    private var r = 0, w = 0, count = 0
    private var lock = os_unfair_lock()
    private(set) var overruns = 0
    init(seconds: Double = 2) { cap = Int(RATE * seconds); buf = [Float](repeating: 0, count: cap * 2) }
    func clear() { os_unfair_lock_lock(&lock); r = 0; w = 0; count = 0; os_unfair_lock_unlock(&lock) }
    var frames: Int { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return count }
    func write(_ l: UnsafePointer<Float>, _ rr: UnsafePointer<Float>, _ n: Int, gain: Float = 1) {
        os_unfair_lock_lock(&lock)
        for i in 0..<n {
            buf[w * 2] = l[i] * gain; buf[w * 2 + 1] = rr[i] * gain
            w = (w + 1) % cap
            if count == cap { r = (r + 1) % cap; overruns += 1 } else { count += 1 }
        }
        os_unfair_lock_unlock(&lock)
    }
    /// n frames into dst (interleaved); missing frames are silence. Returns the frames that were real.
    @discardableResult func read(_ dst: UnsafeMutablePointer<Float>, _ n: Int) -> Int {
        os_unfair_lock_lock(&lock)
        let m = min(n, count)
        for i in 0..<m { dst[i * 2] = buf[r * 2]; dst[i * 2 + 1] = buf[r * 2 + 1]; r = (r + 1) % cap }
        count -= m
        os_unfair_lock_unlock(&lock)
        if m < n { for i in m..<n { dst[i * 2] = 0; dst[i * 2 + 1] = 0 } }
        return m
    }
    /// keep at most `frames` (the listen output stays near real time)
    func trim(to frames: Int) {
        os_unfair_lock_lock(&lock)
        if count > frames { let d = count - frames; r = (r + d) % cap; count = frames }
        os_unfair_lock_unlock(&lock)
    }
}

/// Peak meter fed from the audio threads, read by the UI.
final class Meter {
    private var lock = os_unfair_lock()
    private var l: Float = 0, r: Float = 0
    func feed(_ a: UnsafePointer<Float>, _ b: UnsafePointer<Float>, _ n: Int, gain: Float = 1) {
        var pl: Float = 0, pr: Float = 0
        for i in 0..<n { pl = max(pl, abs(a[i])); pr = max(pr, abs(b[i])) }
        os_unfair_lock_lock(&lock); l = max(l, pl * gain); r = max(r, pr * gain); os_unfair_lock_unlock(&lock)
    }
    /// the peak since the last take, then reset
    func take() -> (Float, Float) { os_unfair_lock_lock(&lock); defer { l = 0; r = 0; os_unfair_lock_unlock(&lock) }; return (l, r) }
}

/// The one sound input of the app; whatever comes in goes to every sink (engine ring, listen ring, meter).
final class AudioIn: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    var sink: ((UnsafePointer<Float>, UnsafePointer<Float>, Int) -> Void)?
    private var session: AVCaptureSession?
    private var tap: ProcTap?
    private let q = DispatchQueue(label: "audio.in")
    private(set) var label = "none"
    private var srcRate = RATE
    // a simple linear resampler for inputs that are not at 48 kHz
    private var pos: Double = 0, lastL: Float = 0, lastR: Float = 0

    func stop() {
        session?.stopRunning(); session = nil
        tap?.stop(); tap = nil
        label = "none"
    }

    func startDevice(_ uniqueID: String) throws {
        stop()
        guard let dev = AVCaptureDevice(uniqueID: uniqueID) else { throw NSError(domain: "audio", code: 1, userInfo: [NSLocalizedDescriptionKey: "That sound input is gone."]) }
        let s = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: dev)
        guard s.canAddInput(input) else { throw NSError(domain: "audio", code: 2, userInfo: [NSLocalizedDescriptionKey: "That sound input cannot be opened."]) }
        s.addInput(input)
        let out = AVCaptureAudioDataOutput()
        out.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true, AVLinearPCMBitDepthKey: 32,
                             AVLinearPCMIsNonInterleaved: true, AVLinearPCMIsBigEndianKey: false, AVSampleRateKey: RATE, AVNumberOfChannelsKey: 2]
        out.setSampleBufferDelegate(self, queue: q)
        guard s.canAddOutput(out) else { throw NSError(domain: "audio", code: 3, userInfo: [NSLocalizedDescriptionKey: "That sound input gives no sound out."]) }
        s.addOutput(out)
        s.startRunning()
        session = s; srcRate = RATE; label = dev.localizedName
    }

    func startApp(_ bundle: String, name: String) async throws {
        stop()
        let t = ProcTap { [weak self] l, r, n in self?.ingest(l, r, n) }
        try await t.start(bundle: bundle)
        tap = t; srcRate = t.rate; label = name
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        var abl = AudioBufferList(); var block: CMBlockBuffer?
        let need = MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: need, alignment: 16); defer { raw.deallocate() }
        let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        _ = abl
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, bufferListSizeNeededOut: nil, bufferListOut: list, bufferListSize: need,
                                                                       blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                                       flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &block) == noErr else { return }
        let bufs = UnsafeMutableAudioBufferListPointer(list)
        let n = CMSampleBufferGetNumSamples(sb)
        guard n > 0, bufs.count > 0, let a = bufs[0].mData?.assumingMemoryBound(to: Float.self) else { return }
        if bufs.count > 1, let b = bufs[1].mData?.assumingMemoryBound(to: Float.self) { ingest(a, b, n) }
        else if bufs[0].mNumberChannels >= 2 {
            let c = Int(bufs[0].mNumberChannels)
            let l = UnsafeMutablePointer<Float>.allocate(capacity: n), r = UnsafeMutablePointer<Float>.allocate(capacity: n)
            defer { l.deallocate(); r.deallocate() }
            for i in 0..<n { l[i] = a[i * c]; r[i] = a[i * c + 1] }
            ingest(l, r, n)
        } else { ingest(a, a, n) }
    }

    private func ingest(_ l: UnsafePointer<Float>, _ r: UnsafePointer<Float>, _ n: Int) {
        guard let sink else { return }
        if abs(srcRate - RATE) < 1 { sink(l, r, n); return }
        // linear resampling to 48 kHz
        let step = srcRate / RATE
        var outL: [Float] = [], outR: [Float] = []
        outL.reserveCapacity(Int(Double(n) / step) + 2); outR.reserveCapacity(outL.capacity)
        while pos < Double(n) {
            let i = Int(pos), f = Float(pos - Double(i))
            let l0 = i == 0 ? lastL : l[i - 1], r0 = i == 0 ? lastR : r[i - 1]
            let l1 = l[min(i, n - 1)], r1 = r[min(i, n - 1)]
            outL.append(l0 + (l1 - l0) * f); outR.append(r0 + (r1 - r0) * f)
            pos += step
        }
        pos -= Double(n); lastL = l[n - 1]; lastR = r[n - 1]
        outL.withUnsafeBufferPointer { a in outR.withUnsafeBufferPointer { b in sink(a.baseAddress!, b.baseAddress!, outL.count) } }
    }
}

/// An output device of the Mac (for the listen output)
struct OutDevice: Hashable { let uid: String; let name: String }

enum CoreAudioDevices {
    private static func prop<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, _ zero: T) -> T? {
        var a = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var v = zero; var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v) == noErr ? v : nil
    }
    static func outputs() -> [OutDevice] {
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &ids) == noErr else { return [] }
        var out: [OutDevice] = []
        for id in ids {
            var sa = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
            var ss: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &sa, 0, nil, &ss) == noErr, ss > 0 else { continue }
            let uid = (prop(id, kAudioDevicePropertyDeviceUID, kAudioObjectPropertyScopeGlobal, "" as CFString) as String?) ?? ""
            let name = (prop(id, kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, "" as CFString) as String?) ?? uid
            if uid.isEmpty || uid.hasPrefix("mantra.") || name.hasPrefix("CADefaultDeviceAggregate") { continue }
            out.append(OutDevice(uid: uid, name: name.trimmingCharacters(in: .whitespaces)))
        }
        return out
    }
}

/// The listen output: what comes in, on any output device, with its own volume; muted = the queue is stopped.
final class Listen {
    let ring = Ring(seconds: 1)
    let meter = Meter()
    private var queue: AudioQueueRef?
    private var device = ""
    var volume: Float = 0.8 { didSet { if let q = queue { AudioQueueSetParameter(q, kAudioQueueParam_Volume, volume) } } }
    private(set) var on = false
    private let frames = 512

    func start(device uid: String) {
        stop()
        guard !uid.isEmpty else { return }
        var fmt = AudioStreamBasicDescription(mSampleRate: RATE, mFormatID: kAudioFormatLinearPCM,
                                              mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 8,
                                              mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var q: AudioQueueRef?
        let me = Unmanaged.passUnretained(self).toOpaque()
        let st = AudioQueueNewOutput(&fmt, { user, q, buf in
            let me = Unmanaged<Listen>.fromOpaque(user!).takeUnretainedValue()
            me.fill(buf); AudioQueueEnqueueBuffer(q, buf, 0, nil)
        }, me, nil, nil, 0, &q)
        guard st == noErr, let q else { return }
        var cf = uid as CFString
        AudioQueueSetProperty(q, kAudioQueueProperty_CurrentDevice, &cf, UInt32(MemoryLayout<CFString>.size))
        AudioQueueSetParameter(q, kAudioQueueParam_Volume, volume)
        ring.clear()
        for _ in 0..<3 {
            var b: AudioQueueBufferRef?
            if AudioQueueAllocateBuffer(q, UInt32(frames * 8), &b) == noErr, let b { fill(b); AudioQueueEnqueueBuffer(q, b, 0, nil) }
        }
        if AudioQueueStart(q, nil) == noErr { queue = q; device = uid; on = true } else { AudioQueueDispose(q, true) }
    }
    private func fill(_ b: AudioQueueBufferRef) {
        ring.trim(to: Int(RATE * 0.12))
        let p = b.pointee.mAudioData.assumingMemoryBound(to: Float.self)
        ring.read(p, frames)
        b.pointee.mAudioDataByteSize = UInt32(frames * 8)
        var pl: Float = 0, pr: Float = 0
        for i in 0..<frames { pl = max(pl, abs(p[i * 2])); pr = max(pr, abs(p[i * 2 + 1])) }
        var l = pl * volume, r = pr * volume
        meter.feed(&l, &r, 1)
    }
    func stop() {
        if let q = queue { AudioQueueStop(q, true); AudioQueueDispose(q, true) }
        queue = nil; on = false
    }
}
