// mantraproduction.org Streamer Companion (Marko, 13.12.2026): picture and sound in, one STREAM button, out to the stream
// page of stream.mantraproduction.org that you pick (or create). Picture: a camera (OBS Virtual Camera, NDI Virtual Camera,
// webcams), a screen, or any application; sound: an input device (BlackHole, a microphone, an interface) or any application's
// own sound (CoreAudio process tap, the module of Sound Recorder (Mantra)). A listen output with its own volume and mute.
// The engine is the bundled ffmpeg (LGPL, with SRT): raw picture and sound go to it through two FIFOs, it encodes H.264
// (VideoToolbox) and AAC and sends MPEG-TS by SRT to the relay (MediaMTX on chromium-vm), path ev-<slug>.
import SwiftUI
import AppKit

let VERSION = 1
let APP_NAME = "mantraproduction.org Streamer Companion"
let SITE = "https://stream.mantraproduction.org"
let RELAY_HOST = "relay.ples-duse.org"
let RELAY_SRT_PORT = 8890

@main
enum Main {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        let a = CommandLine.arguments
        if let i = a.firstIndex(of: "--selftest") {
            exit(SelfTest.run(out: i + 1 < a.count ? a[i + 1] : NSTemporaryDirectory() + "selftest.ts") ? 0 : 1)
        }
        CompanionApp.main()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.activate(ignoringOtherApps: true)
        Model.shared.boot()
        Updater.checkAtStart()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if Model.shared.streaming {
            let al = NSAlert(); al.messageText = "You are live."; al.informativeText = "Quit and stop the stream?"
            al.addButton(withTitle: "Stop and quit"); al.addButton(withTitle: "Keep streaming")
            if al.runModal() != .alertFirstButtonReturn { return .terminateCancel }
        }
        Model.shared.shutdown()
        return .terminateNow
    }
}

struct CompanionApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var m = Model.shared
    var body: some Scene {
        WindowGroup(APP_NAME) {
            MainView().environmentObject(m).frame(minWidth: 1060, minHeight: 660)
                .preferredColorScheme(.dark)
        }
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for updates…") { Updater.checkAtStart(delay: 0, manual: true) }
                Button("Keys…") { m.showKeys = true }
            }
        }
    }
}
