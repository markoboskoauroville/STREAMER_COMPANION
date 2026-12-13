// Picture: a camera (AVCaptureSession: OBS Virtual Camera, NDI Virtual Camera, webcams), a screen or one application's
// windows (ScreenCaptureKit). Every frame is scaled (letterboxed) into the stream's size as NV12 by VideoToolbox; the
// newest frame is kept for the engine and the preview.
import Foundation
import AVFoundation
import ScreenCaptureKit
import VideoToolbox
import CoreImage
import os

final class LatestFrame {
    private var lock = os_unfair_lock()
    private var pb: CVPixelBuffer?
    private(set) var count = 0
    func put(_ p: CVPixelBuffer) { os_unfair_lock_lock(&lock); pb = p; count += 1; os_unfair_lock_unlock(&lock) }
    func get() -> CVPixelBuffer? { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return pb }
    func clear() { os_unfair_lock_lock(&lock); pb = nil; os_unfair_lock_unlock(&lock) }
}

/// Scales any picture into W x H NV12 (video range), letterboxed.
final class Scaler {
    let w: Int, h: Int
    private var session: VTPixelTransferSession?
    private var pool: CVPixelBufferPool?
    init(w: Int, h: Int) {
        self.w = w; self.h = h
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session)
        if let s = session { VTSessionSetProperty(s, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Letterbox) }
        let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                    kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
                                    kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
    }
    func scale(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        guard let session, let pool else { return nil }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let out else { return nil }
        // black first: the letterbox bars
        CVPixelBufferLockBaseAddress(out, [])
        if let y = CVPixelBufferGetBaseAddressOfPlane(out, 0) { memset(y, 16, CVPixelBufferGetBytesPerRowOfPlane(out, 0) * h) }
        if let uv = CVPixelBufferGetBaseAddressOfPlane(out, 1) { memset(uv, 128, CVPixelBufferGetBytesPerRowOfPlane(out, 1) * (h / 2)) }
        CVPixelBufferUnlockBaseAddress(out, [])
        CVBufferSetAttachment(out, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(out, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(out, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        return VTPixelTransferSessionTransferImage(session, from: src, to: out) == noErr ? out : nil
    }
}

enum VideoKind: Hashable { case none, camera(String), display(UInt32), app(String) }

struct VideoChoice: Hashable, Identifiable {
    let kind: VideoKind; let name: String; let group: String
    var id: String { "\(kind)" }
}

final class VideoIn: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, SCStreamOutput, SCStreamDelegate {
    let latest = LatestFrame()
    var scaler = Scaler(w: 1920, h: 1080)
    var onError: ((String) -> Void)?
    private var session: AVCaptureSession?
    private var stream: SCStream?
    private let q = DispatchQueue(label: "video.in")
    private(set) var label = "none"

    static func cameras() -> [AVCaptureDevice] {
        var types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .external]
        if #available(macOS 14.0, *) { types.append(.continuityCamera) }
        var list = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified).devices
        for d in AVCaptureDevice.devices(for: .video) where !list.contains(where: { $0.uniqueID == d.uniqueID }) { list.append(d) }
        return list
    }

    func stop() {
        session?.stopRunning(); session = nil
        if let s = stream { stream = nil; s.stopCapture { _ in } }
        latest.clear(); label = "none"
    }

    func startCamera(_ uniqueID: String) throws {
        stop()
        guard let dev = AVCaptureDevice(uniqueID: uniqueID) else { throw NSError(domain: "video", code: 1, userInfo: [NSLocalizedDescriptionKey: "That camera is gone."]) }
        let s = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: dev)
        guard s.canAddInput(input) else { throw NSError(domain: "video", code: 2, userInfo: [NSLocalizedDescriptionKey: "That camera cannot be opened (is another app holding it?)."]) }
        s.addInput(input)
        let out = AVCaptureVideoDataOutput()
        out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        out.alwaysDiscardsLateVideoFrames = true
        out.setSampleBufferDelegate(self, queue: q)
        guard s.canAddOutput(out) else { throw NSError(domain: "video", code: 3, userInfo: [NSLocalizedDescriptionKey: "That camera gives no picture out."]) }
        s.addOutput(out)
        s.startRunning()
        session = s; label = dev.localizedName
    }

    func startScreen(display: UInt32?, appBundle: String?) async throws {
        stop()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let filter: SCContentFilter
        var name = "Screen"
        if let b = appBundle {
            guard let app = content.applications.first(where: { $0.bundleIdentifier == b }) else { throw NSError(domain: "video", code: 4, userInfo: [NSLocalizedDescriptionKey: "That application has no window on screen."]) }
            // the display that holds most of the app's windows
            let wins = content.windows.filter { $0.owningApplication?.bundleIdentifier == b && $0.isOnScreen && $0.frame.width > 50 }
            let big = wins.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height })
            let disp = content.displays.first(where: { d in big.map { w in d.frame.intersects(w.frame) } ?? false }) ?? content.displays.first
            guard let disp else { throw NSError(domain: "video", code: 5, userInfo: [NSLocalizedDescriptionKey: "No display."]) }
            filter = SCContentFilter(display: disp, including: [app], exceptingWindows: [])
            name = app.applicationName
        } else {
            guard let disp = content.displays.first(where: { $0.displayID == display }) ?? content.displays.first else { throw NSError(domain: "video", code: 5, userInfo: [NSLocalizedDescriptionKey: "No display."]) }
            filter = SCContentFilter(display: disp, excludingWindows: [])
            name = "Screen \(disp.displayID)"
        }
        let cfg = SCStreamConfiguration()
        cfg.width = scaler.w; cfg.height = scaler.h
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        cfg.queueDepth = 5; cfg.showsCursor = true; cfg.capturesAudio = false
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: q)
        try await s.startCapture()
        stream = s; label = name
    }

    // cameras
    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sb), let o = scaler.scale(pb) else { return }
        latest.put(o)
    }
    // screens and apps
    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid,
              let att = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = att[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sb), let o = scaler.scale(pb) else { return }
        latest.put(o)
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError?("The screen capture stopped: \(error.localizedDescription)")
    }
}

/// The preview picture (a few per second, for the window only)
enum Preview {
    static let ctx = CIContext(options: [.cacheIntermediates: false])
    static func image(_ pb: CVPixelBuffer) -> CGImage? {
        let ci = CIImage(cvPixelBuffer: pb)
        let s = 640.0 / ci.extent.width
        return ctx.createCGImage(ci.transformed(by: CGAffineTransform(scaleX: s, y: s)), from: CGRect(x: 0, y: 0, width: 640, height: ci.extent.height * s))
    }
}
