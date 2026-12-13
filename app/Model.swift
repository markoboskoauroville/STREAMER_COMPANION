// The state of the window: the choices, the levels, the streams of the site, the STREAM button.
import SwiftUI
import AVFoundation
import ScreenCaptureKit
import AppKit

enum AudioKind: Hashable { case none, device(String), app(String) }
struct AudioChoice: Hashable, Identifiable { let kind: AudioKind; let name: String; let group: String; var id: String { "\(kind)" } }

struct Quality: Hashable, Identifiable {
    let name: String; let w: Int; let h: Int; let kbps: Int
    var id: String { name }
    static let all = [Quality(name: "1080p · 30 fps · 5 Mb/s", w: 1920, h: 1080, kbps: 5000),
                      Quality(name: "1080p · 30 fps · 3.5 Mb/s", w: 1920, h: 1080, kbps: 3500),
                      Quality(name: "720p · 30 fps · 2.5 Mb/s", w: 1280, h: 720, kbps: 2500)]
}

final class Model: ObservableObject {
    static let shared = Model()
    let videoIn = VideoIn()
    let audioIn = AudioIn()
    let listen = Listen()
    let inMeter = Meter()
    lazy var engine = Engine(video: videoIn.latest)
    private let d = UserDefaults.standard

    // choices
    @Published var videoChoices: [VideoChoice] = []
    @Published var audioChoices: [AudioChoice] = []
    @Published var outputs: [OutDevice] = []
    @Published var video: VideoKind = .none { didSet { if video != oldValue { applyVideo() } } }
    @Published var audio: AudioKind = .none { didSet { if audio != oldValue { applyAudio() } } }
    @Published var quality = Quality.all[0] { didSet { if quality != oldValue { d.set(quality.name, forKey: "quality"); videoIn.scaler = Scaler(w: quality.w, h: quality.h); applyVideo() } } }
    // listen output
    @Published var listenDevice = "" { didSet { d.set(listenDevice, forKey: "listenDevice"); applyListen() } }
    @Published var listenMuted = true { didSet { applyListen() } }
    @Published var listenVolume: Double = 0.8 { didSet { listen.volume = Float(listenVolume); d.set(listenVolume, forKey: "listenVolume") } }
    @Published var listenWarning = ""
    // levels
    @Published var inLevel: (Float, Float) = (0, 0)
    @Published var outLevel: (Float, Float) = (0, 0)
    @Published var preview: CGImage?
    @Published var sourceNote = ""
    // site
    @Published var events: [SiteEvent] = []
    @Published var target = "" { didSet { d.set(target, forKey: "target"); if target != oldValue { recordKnown = false; recording = nil; recordNote = ""; Task { await self.loadRecord() } } } }
    @Published var siteNote = ""
    @Published var newName = ""
    @Published var newListed = true
    @Published var autoStatus = false { didSet { d.set(autoStatus, forKey: "autoStatus") } }
    @Published var recordOn = false
    @Published var recordKnown = false
    @Published var recording: Site.Recording?
    @Published var recordNote = ""
    private var recordBusy = false
    @Published var showKeys = false
    @Published var keysNote = ""
    // streaming
    @Published var state: Engine.State = .idle
    @Published var stats = EngineStats()
    @Published var started: Date?
    @Published var onAir = false
    var streaming: Bool { state != .idle && !({ if case .failed = state { return true }; return false }()) }

    private var timer: Timer?
    private var slow: Timer?

    func boot() {
        quality = Quality.all.first { $0.name == d.string(forKey: "quality") } ?? Quality.all[0]
        listenVolume = d.object(forKey: "listenVolume") as? Double ?? 0.8
        autoStatus = d.bool(forKey: "autoStatus")
        target = d.string(forKey: "target") ?? ""
        audioIn.sink = { [weak self] l, r, n in
            guard let self else { return }
            self.inMeter.feed(l, r, n)
            self.engine.sound.write(l, r, n)
            if self.listen.on { self.listen.ring.write(l, r, n) }
        }
        videoIn.onError = { [weak self] m in DispatchQueue.main.async { self?.sourceNote = m } }
        engine.onState = { [weak self] s in
            guard let self else { return }
            self.state = s
            if s == .live, self.started == nil { self.started = Date() }
            if s == .idle { self.started = nil; self.onAir = false }
        }
        engine.onStats = { [weak self] s in self?.stats = s }
        refreshSources()
        listenDevice = d.string(forKey: "listenDevice") ?? ""
        // the last choices come back
        if let v = d.string(forKey: "video"), let c = videoChoices.first(where: { $0.id == v }) { video = c.kind }
        else if let obs = videoChoices.first(where: { $0.name.localizedCaseInsensitiveContains("OBS Virtual Camera") }) { video = obs.kind }
        if let a = d.string(forKey: "audio"), let c = audioChoices.first(where: { $0.id == a }) { audio = c.kind }
        else if let bh = audioChoices.first(where: { $0.name.localizedCaseInsensitiveContains("BlackHole") }) { audio = bh.kind }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 15, repeats: true) { [weak self] _ in self?.tick() }
        var n = 0
        slow = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            n += 1
            guard let self else { return }
            if n % 30 == 0 { Task { await self.loadRecord() } }
            if n % 5 == 0, self.streaming, !self.target.isEmpty { let s = self.target; Task { let on = await Site.onAir(s); await MainActor.run { self.onAir = on } } }
        }
        if Keys.api == nil || Keys.relay == nil { showKeys = true }
        Task { await loadEvents() }
    }

    func shutdown() { stopStream(); videoIn.stop(); audioIn.stop(); listen.stop() }

    private var previewCount = 0
    private func tick() {
        let i = inMeter.take(), o = listen.meter.take()
        inLevel = (max(i.0, inLevel.0 * 0.8), max(i.1, inLevel.1 * 0.8))
        outLevel = listen.on ? (max(o.0, outLevel.0 * 0.8), max(o.1, outLevel.1 * 0.8)) : (0, 0)
        previewCount += 1
        if previewCount % 2 == 0, let pb = videoIn.latest.get() { preview = Preview.image(pb) }
        if videoIn.latest.get() == nil, video == .none { preview = nil }
    }

    // MARK: sources
    func refreshSources() {
        var v: [VideoChoice] = [VideoChoice(kind: .none, name: "No picture (black)", group: "")]
        for c in VideoIn.cameras() { v.append(VideoChoice(kind: .camera(c.uniqueID), name: c.localizedName, group: "Cameras")) }
        var a: [AudioChoice] = [AudioChoice(kind: .none, name: "No sound", group: "")]
        var adevs = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
        for dd in AVCaptureDevice.devices(for: .audio) where !adevs.contains(where: { $0.uniqueID == dd.uniqueID }) { adevs.append(dd) }
        for dd in adevs { a.append(AudioChoice(kind: .device(dd.uniqueID), name: dd.localizedName, group: "Sound inputs")) }
        // apps that make sound now (CoreAudio process objects), any regular app
        let me = Bundle.main.bundleIdentifier ?? ""
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && !$0.isTerminated && $0.bundleIdentifier != nil && $0.bundleIdentifier != me }
            .sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
        for app in apps {
            let b = app.bundleIdentifier!, name = app.localizedName ?? b
            v.append(VideoChoice(kind: .app(b), name: name, group: "Applications (picture)"))
            let sounding = !ProcTap.processes(b).isEmpty
            a.append(AudioChoice(kind: .app(b), name: name + (sounding ? "  ♪" : ""), group: "Applications (their own sound)"))
        }
        outputs = CoreAudioDevices.outputs()
        videoChoices = v; audioChoices = a
        Task {
            if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) {
                let screens = content.displays.enumerated().map { i, dsp in VideoChoice(kind: .display(dsp.displayID), name: "Screen \(i + 1) (\(dsp.width)×\(dsp.height))", group: "Screens") }
                await MainActor.run {
                    var vv = self.videoChoices.filter { if case .display = $0.kind { return false }; return true }
                    let at = vv.firstIndex { if case .app = $0.kind { return true }; return false } ?? vv.count
                    vv.insert(contentsOf: screens, at: at)
                    self.videoChoices = vv
                }
            }
        }
    }

    private func applyVideo() {
        d.set("\(video)", forKey: "video")
        sourceNote = ""
        let v = video
        switch v {
        case .none: videoIn.stop()
        case .camera(let id):
            do { try videoIn.startCamera(id) } catch { sourceNote = error.localizedDescription }
        case .display(let id):
            Task { do { try await videoIn.startScreen(display: id, appBundle: nil) } catch { await MainActor.run { self.sourceNote = self.permissionNote(error) } } }
        case .app(let b):
            Task { do { try await videoIn.startScreen(display: nil, appBundle: b) } catch { await MainActor.run { self.sourceNote = self.permissionNote(error) } } }
            // an application's picture brings its own sound, unless a sound was chosen on purpose
            if case .none = audio { audio = .app(b) }
        }
    }
    private func permissionNote(_ e: Error) -> String {
        let m = e.localizedDescription
        return m.localizedCaseInsensitiveContains("declined") || m.localizedCaseInsensitiveContains("permission") || m.localizedCaseInsensitiveContains("TCC")
            ? "Allow Screen Recording for this app: System Settings → Privacy & Security → Screen & System Audio Recording." : m
    }

    private func applyAudio() {
        d.set("\(audio)", forKey: "audio")
        let a = audio
        switch a {
        case .none: audioIn.stop()
        case .device(let id):
            do { try audioIn.startDevice(id) } catch { sourceNote = error.localizedDescription }
        case .app(let b):
            let name = NSRunningApplication.runningApplications(withBundleIdentifier: b).first?.localizedName ?? b
            Task { do { try await audioIn.startApp(b, name: name) } catch { await MainActor.run { self.sourceNote = error.localizedDescription } } }
        }
        applyListen()
    }

    /// the listen output; refused when it would play back into the input it listens to (a loopback)
    private func applyListen() {
        listenWarning = ""
        guard !listenMuted, !listenDevice.isEmpty else { listen.stop(); return }
        if case .device(let id) = audio, let inName = AVCaptureDevice(uniqueID: id)?.localizedName,
           let out = outputs.first(where: { $0.uid == listenDevice }), out.name == inName {
            listen.stop(); listenWarning = "Listening on \(out.name) would feed it back into itself."; return
        }
        listen.start(device: listenDevice); listen.volume = Float(listenVolume)
    }

    // MARK: site
    @MainActor func loadEvents() async {
        guard Keys.api != nil else { siteNote = "Add the site API key (Keys…) to see your streams."; return }
        do { events = try await Site.events(); siteNote = events.isEmpty ? "No streams yet: make one below." : "" }
        catch { siteNote = error.localizedDescription }
    }
    @MainActor func createEvent() async {
        let name = newName.trimmingCharacters(in: .whitespaces); guard !name.isEmpty else { return }
        do { let e = try await Site.create(title: name, listed: newListed); newName = ""; await loadEvents(); target = e.slug }
        catch { siteNote = error.localizedDescription }
    }
    /// the site's "record this stream to Google Drive" value and the newest recording of the selected stream
    @MainActor func loadRecord() async {
        let s = target
        guard !s.isEmpty, Keys.api != nil, !recordBusy else { return }
        do { let i = try await Site.record(s); if s == target, !recordBusy { recordOn = i.record; recordKnown = true; recording = i.latest; recordNote = "" } }
        catch { if s == target { recordNote = error.localizedDescription } }
    }
    @MainActor func setRecord(_ on: Bool) async {
        let s = target
        guard !s.isEmpty else { return }
        let before = recordOn
        recordOn = on; recordBusy = true; recordNote = ""
        defer { recordBusy = false }
        do { let i = try await Site.setRecord(s, on); if s == target { recordOn = i.record; recordKnown = true; recording = i.latest } }
        catch { if s == target { recordOn = before; recordNote = "Could not change recording: " + error.localizedDescription } }
    }
    var targetEvent: SiteEvent? { events.first { $0.slug == target } }

    // MARK: the button
    @MainActor func toggle() async { if streaming { stopStream() } else { await startStream() } }

    @MainActor func startStream() async {
        guard let key = Keys.relay else { showKeys = true; keysNote = "The relay key is needed to stream."; return }
        let slug = target.trimmingCharacters(in: .whitespaces).lowercased()
        guard !slug.isEmpty else { siteNote = "Pick the stream to go to."; return }
        var path = "ev-" + slug
        if let e = targetEvent {
            path = e.path
            if e.source.isEmpty { try? await Site.setSource(slug, path) }
        }
        engine.start(target: Site.srtURL(path: path, key: key), secret: key, w: quality.w, h: quality.h, fps: 30, vkbps: quality.kbps)
        if autoStatus, Keys.api != nil { try? await Site.setStatus(slug, "live") }
    }

    func stopStream() {
        let was = streaming
        engine.stop()
        if was, autoStatus, Keys.api != nil, !target.isEmpty { let s = target; Task { try? await Site.setStatus(s, "ended") } }
    }

    // MARK: keys
    @MainActor func importKeys() {
        let p = NSOpenPanel(); p.allowsMultipleSelection = true; p.canChooseDirectories = false
        p.message = "Choose the key files: the site's API key (one line ms_…) and the relay key file."
        p.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/API")
        guard p.runModal() == .OK else { return }
        var found: [String] = []
        for u in p.urls { found += Keys.importFile(u) }
        keysNote = found.isEmpty ? "No key found in that file." : "Saved in the Keychain: " + Array(Set(found)).sorted().joined(separator: ", ") + "."
        objectWillChange.send()
        Task { await loadEvents() }
    }
}
