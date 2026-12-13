// The window: sources on the left, the picture and the big STREAM button in the middle, the site's streams on the right.
// Colours of the stream site: warm black, cream, champagne gold.
import SwiftUI
import AppKit

extension Color {
    static let ink = Color(red: 0x0f / 255, green: 0x0d / 255, blue: 0x0b / 255)
    static let panel = Color(red: 0x1a / 255, green: 0x17 / 255, blue: 0x14 / 255)
    static let cream = Color(red: 0xf3 / 255, green: 0xec / 255, blue: 0xdf / 255)
    static let gold = Color(red: 0xd4 / 255, green: 0xad / 255, blue: 0x5a / 255)
    static let liveRed = Color(red: 0.86, green: 0.2, blue: 0.2)
}

struct Caps: View {
    let t: String
    var body: some View { Text(t.uppercased()).font(.system(size: 10, weight: .semibold)).tracking(1.6).foregroundColor(.gold) }
}

struct LevelBar: View {
    let v: Float
    var body: some View {
        GeometryReader { g in
            let db = v > 0 ? 20 * log10(Double(v)) : -90
            let f = max(0, min(1, (db + 60) / 60))
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2).fill(Color.white.opacity(0.07))
                RoundedRectangle(cornerRadius: 2).fill(LinearGradient(colors: [.green, .yellow, .red], startPoint: .leading, endPoint: .trailing))
                    .mask(alignment: .leading) { Rectangle().frame(width: g.size.width * f) }
            }
        }.frame(height: 6)
    }
}

struct Meter2: View {
    let l: Float, r: Float
    var body: some View {
        HStack(spacing: 8) {
            VStack(spacing: 3) { LevelBar(v: l); LevelBar(v: r) }
            let db = max(l, r) > 0 ? 20 * log10(Double(max(l, r))) : -90
            Text(db <= -89 ? "–∞" : String(format: "%.0f dB", db)).font(.system(size: 10).monospacedDigit()).foregroundColor(.secondary).frame(width: 42, alignment: .trailing)
        }
    }
}

struct MainView: View {
    @EnvironmentObject var m: Model
    var body: some View {
        HStack(spacing: 0) {
            sources.frame(width: 300).background(Color.panel)
            Divider()
            stage.frame(maxWidth: .infinity)
            Divider()
            streams.frame(width: 300).background(Color.panel)
        }
        .background(Color.ink)
        .sheet(isPresented: $m.showKeys) { KeysView().environmentObject(m) }
    }

    // MARK: left: picture, sound, listen
    var sources: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack { Caps(t: "Picture"); Spacer(); Button { m.refreshSources() } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(.borderless).help("Look for cameras, screens and apps again") }
                    Picker("", selection: $m.video) {
                        ForEach(groups(m.videoChoices.map { ($0.group, $0.name, $0.kind) }), id: \.0) { g in
                            if g.0.isEmpty { ForEach(g.1, id: \.2) { c in Text(c.1).tag(c.2) } }
                            else { Section(g.0) { ForEach(g.1, id: \.2) { c in Text(c.1).tag(c.2) } } }
                        }
                    }.labelsHidden()
                    Picker("", selection: $m.quality) { ForEach(Quality.all) { q in Text(q.name).tag(q) } }.labelsHidden()
                }
                VStack(alignment: .leading, spacing: 6) {
                    Caps(t: "Sound")
                    Picker("", selection: $m.audio) {
                        ForEach(groups(m.audioChoices.map { ($0.group, $0.name, $0.kind) }), id: \.0) { g in
                            if g.0.isEmpty { ForEach(g.1, id: \.2) { c in Text(c.1).tag(c.2) } }
                            else { Section(g.0) { ForEach(g.1, id: \.2) { c in Text(c.1).tag(c.2) } } }
                        }
                    }.labelsHidden()
                    Meter2(l: m.inLevel.0, r: m.inLevel.1)
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Caps(t: "Listen")
                        Spacer()
                        Toggle(isOn: Binding(get: { !m.listenMuted }, set: { m.listenMuted = !$0 })) { Text(m.listenMuted ? "Muted" : "On").font(.caption) }
                            .toggleStyle(.switch).controlSize(.mini)
                    }
                    Picker("", selection: $m.listenDevice) {
                        Text("Choose an output").tag("")
                        ForEach(m.outputs, id: \.uid) { o in Text(o.name).tag(o.uid) }
                    }.labelsHidden()
                    HStack { Image(systemName: "speaker.fill").font(.caption); Slider(value: $m.listenVolume, in: 0...1); Image(systemName: "speaker.wave.3.fill").font(.caption) }
                    Meter2(l: m.outLevel.0, r: m.outLevel.1)
                    if !m.listenWarning.isEmpty { Text(m.listenWarning).font(.caption).foregroundColor(.orange) }
                    Text("Hear what goes out on any output. Muted by default, so a loopback never feeds back.").font(.caption2).foregroundColor(.secondary)
                }
                if !m.sourceNote.isEmpty { Text(m.sourceNote).font(.caption).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true) }
                Spacer()
            }.padding(16)
        }
    }

    // MARK: middle: preview, button, status
    var stage: some View {
        VStack(spacing: 18) {
            ZStack {
                Rectangle().fill(Color.black)
                if let img = m.preview { Image(decorative: img, scale: 1).resizable().aspectRatio(contentMode: .fit) }
                else { Text("No picture").foregroundColor(.secondary) }
                if m.state == .live {
                    VStack { HStack { Spacer(); Text("● LIVE").font(.system(size: 12, weight: .bold)).padding(.horizontal, 8).padding(.vertical, 3).background(Color.liveRed).cornerRadius(4).padding(10) }; Spacer() }
                }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay(RoundedRectangle(cornerRadius: 2).stroke(Color.gold.opacity(0.35), lineWidth: 1))
            Button { Task { await m.toggle() } } label: {
                Text(m.streaming ? "STOP" : "STREAM").font(.system(size: 26, weight: .bold)).tracking(4)
                    .frame(width: 260, height: 64)
                    .background(m.streaming ? Color.liveRed : Color.gold).foregroundColor(m.streaming ? .white : .ink).cornerRadius(32)
            }.buttonStyle(.plain).keyboardShortcut(.space, modifiers: [.command])
            status
            Spacer()
        }.padding(22)
    }

    var stateText: (String, Color) {
        switch m.state {
        case .idle: return ("Not streaming", .secondary)
        case .starting: return ("Connecting…", .yellow)
        case .live: return (m.onAir ? "Live · on the page" : "Live · reaching the relay…", m.onAir ? .green : .yellow)
        case .retrying(let w): return ("Reconnecting: \(w)", .orange)
        case .failed(let w): return ("Stopped: \(w)", .red)
        }
    }

    var status: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) { Circle().fill(stateText.1).frame(width: 9, height: 9); Text(stateText.0).lineLimit(2) }
            if m.streaming {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    HStack(spacing: 22) {
                        stat("Time", duration)
                        stat("Bitrate", String(format: "%.0f kb/s", m.stats.kbps))
                        stat("Frames", "\(m.stats.frames)")
                        stat("Dropped", "\(m.stats.dropped + m.stats.late)")
                        stat("Speed", m.stats.speed.isEmpty ? "–" : m.stats.speed)
                    }
                }
            }
            if let e = m.targetEvent ?? (m.target.isEmpty ? nil : SiteEvent(slug: m.target, title: m.target, status: "", source: "", start: nil, visibility: "")) {
                Link("Open page: stream.mantraproduction.org/\(e.slug)", destination: e.url).font(.callout).foregroundColor(.gold)
            }
        }
    }
    var duration: String {
        guard let s = m.started else { return "0:00" }
        let t = Int(Date().timeIntervalSince(s)); return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }
    func stat(_ k: String, _ v: String) -> some View {
        VStack(spacing: 2) { Caps(t: k); Text(v).font(.system(size: 13).monospacedDigit()) }
    }

    // MARK: right: the site's streams
    var streams: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack { Caps(t: "Stream to"); Spacer(); Button { Task { await m.loadEvents() } } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(.borderless).help("Read the streams again") }
            List(selection: Binding(get: { m.target.isEmpty ? nil : m.target }, set: { if let s = $0, !m.streaming { m.target = s } })) {
                ForEach(m.events) { e in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack { Text(e.title).font(.system(size: 13, weight: .medium)).lineLimit(2); Spacer(); pill(e.status) }
                        Text(e.when.isEmpty ? e.slug : e.when + " · " + e.slug).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                    }.padding(.vertical, 3).tag(e.slug)
                }
            }.listStyle(.sidebar).scrollContentBackground(.hidden).frame(minHeight: 200).disabled(m.streaming)
            if !m.siteNote.isEmpty { Text(m.siteNote).font(.caption).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true) }
            HStack { Text("Address").font(.caption).foregroundColor(.secondary); TextField("slug", text: $m.target).textFieldStyle(.roundedBorder).disabled(m.streaming) }
            Divider()
            recordBox
            Divider()
            Caps(t: "New stream")
            TextField("Name, e.g. Božićni koncert 2026", text: $m.newName).textFieldStyle(.roundedBorder).onSubmit { Task { await m.createEvent() } }
            HStack {
                Toggle("Listed on the home page", isOn: $m.newListed).font(.caption)
                Spacer()
                Button("Create") { Task { await m.createEvent() } }.disabled(m.newName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            Divider()
            Toggle("Set the page LIVE on start and ENDED on stop", isOn: $m.autoStatus).font(.caption)
            Text("Without it the page still shows the player whenever the stream arrives.").font(.caption2).foregroundColor(.secondary)
            Spacer()
            HStack {
                Button("Keys…") { m.showKeys = true }
                Spacer()
                Text("v\(VERSION)").font(.caption2).foregroundColor(.secondary)
            }
        }.padding(16)
    }
    var recordBox: some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle(isOn: Binding(get: { m.recordOn }, set: { v in Task { await m.setRecord(v) } })) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Record to Google Drive").font(.system(size: 12, weight: .semibold))
                    Text("Snimaj na Google Drive").font(.system(size: 11)).foregroundColor(.secondary)
                }
            }.toggleStyle(.switch).disabled(m.target.isEmpty || !m.recordKnown)
            if m.target.isEmpty { Text("Pick a stream · Odaberi stream").font(.caption2).foregroundColor(.secondary) }
            if !m.recordNote.isEmpty { Text(m.recordNote).font(.caption).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true) }
            if let r = m.recording { recordingLine(r) }
        }
    }
    @ViewBuilder func recordingLine(_ r: Site.Recording) -> some View {
        switch r.state {
        case "done":
            let t = Int(r.duration); let hms = String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
            VStack(alignment: .leading, spacing: 2) {
                Text("Recorded · Snimljeno: \(r.file) \(hms), \(r.ok ? "OK" : "check")").font(.caption).foregroundColor(r.ok ? .green : .orange).fixedSize(horizontal: false, vertical: true)
                if let u = URL(string: r.link), !r.link.isEmpty { Link("Open on Google Drive", destination: u).font(.caption).foregroundColor(.gold) }
            }
        case "failed":
            Text("Recording failed · Snimanje nije uspjelo" + (r.note.isEmpty ? "" : ": " + r.note)).font(.caption).foregroundColor(.red).fixedSize(horizontal: false, vertical: true)
        default:
            let w = r.state == "waiting" ? "Waiting · Čeka" : r.state == "assembling" ? "Assembling · Sastavlja se" : r.state == "uploading" ? "Uploading · Šalje se na Drive" : r.state
            Text(w + (r.file.isEmpty ? "" : ": " + r.file)).font(.caption).foregroundColor(.yellow)
        }
    }
    func pill(_ s: String) -> some View {
        let c: Color = s == "live" ? .liveRed : s == "soon" ? .gold : .secondary
        return Text(s.uppercased()).font(.system(size: 9, weight: .bold)).tracking(1).padding(.horizontal, 6).padding(.vertical, 2)
            .overlay(RoundedRectangle(cornerRadius: 3).stroke(c, lineWidth: 1)).foregroundColor(c)
    }

    /// keeps the order, one section per group
    func groups<K: Hashable>(_ items: [(String, String, K)]) -> [(String, [(String, String, K)])] {
        var out: [(String, [(String, String, K)])] = []
        for it in items { if let i = out.firstIndex(where: { $0.0 == it.0 }) { out[i].1.append(it) } else { out.append((it.0, [it])) } }
        return out
    }
}

struct KeysView: View {
    @EnvironmentObject var m: Model
    @Environment(\.dismiss) var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Keys").font(.title2.weight(.semibold))
            Text("Choose the key files once; the keys are kept in the macOS Keychain and never shown.").font(.callout).foregroundColor(.secondary)
            row("Site API key", "Admin → API keys → Create, saved as a file (one line ms_…). Lists and creates your streams.", Keys.api, "site-api-key")
            row("Relay key", "The relay's publish key file. Needed to stream.", Keys.relay, "relay-publish-key")
            if !m.keysNote.isEmpty { Text(m.keysNote).font(.callout).foregroundColor(.gold) }
            HStack { Button("Choose key files…") { m.importKeys() }.keyboardShortcut(.defaultAction); Spacer(); Button("Close") { dismiss() } }
        }.padding(24).frame(width: 520)
    }
    func row(_ t: String, _ sub: String, _ v: String?, _ acct: String) -> some View {
        HStack(alignment: .top) {
            Image(systemName: v == nil ? "circle" : "checkmark.circle.fill").foregroundColor(v == nil ? .secondary : .green)
            VStack(alignment: .leading, spacing: 2) {
                Text(t + (v == nil ? ": not saved" : ": saved, ends \(Keys.tail(v))")).font(.callout.weight(.medium))
                Text(sub).font(.caption).foregroundColor(.secondary)
            }
            Spacer()
            if v != nil { Button("Remove") { Keys.remove(acct); m.objectWillChange.send() }.buttonStyle(.borderless) }
        }
    }
}
