import AppKit
import Network
import SwiftUI
import VisorKit

/// A sound, a card in the corner and, when another program is in front, a bouncing Dock icon.
@MainActor
final class Notifier {
    let banner = Banner()

    func send(_ tone: Tone, _ title: String, _ text: String) {
        Log.write("note: \(title). \(text)")
        NSSound(named: "Glass")?.play()
        banner.show(title, text, sticky: tone == .attention)
        if !NSApp.isActive { NSApp.requestUserAttention(tone == .news ? .informationalRequest : .criticalRequest) }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let notifier = Notifier()
    private var window: NSWindow!
    private var engine: Engine!
    private var localNetwork: NWConnection?

    func applicationDidFinishLaunching(_ n: Notification) {
        engine = Engine(glasses: RealGlasses(), folder: Store().exportDirectory()) { [notifier] in notifier.send($0, $1, $2) }
        try? FileManager.default.createDirectory(at: engine.folder, withIntermediateDirectories: true)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 620), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = L("Glasses Videos")
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: MainView(engine: engine, thumbs: Thumbnails(), login: { [weak self] in self?.login() }))
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        notifier.banner.onClick = { [weak self] in NSApp.activate(ignoringOtherApps: true); self?.window.makeKeyAndOrderFront(nil) }
        askForLocalNetwork()
        Log.write("=== opened")
        engine.start()
    }

    /// macOS asks once whether the app may use the local network. Better now than in the middle of a transfer.
    private func askForLocalNetwork() {
        guard let mine = MacWifi.address(MacWifi.interface()) else { return }
        let router = mine.split(separator: ".").prefix(3).joined(separator: ".") + ".1"
        let c = NWConnection(host: NWEndpoint.Host(router), port: 9, using: .udp)
        c.stateUpdateHandler = { if case .ready = $0 { c.send(content: Data([0]), completion: .contentProcessed { _ in }) } }
        c.start(queue: .main)
        localNetwork = c
    }

    private func login() {
        guard let tool = Bundle.main.url(forAuxiliaryExecutable: "visor-mac") else { return }
        let p = Process()
        p.executableURL = tool
        p.arguments = ["login", "--window"]
        p.terminationHandler = { p in
            let ok = p.terminationStatus == 0
            Log.write("login window closed, status \(p.terminationStatus)")
            Task { @MainActor in if ok { self.engine.takeOwnership() } }
        }
        try? p.run()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { !engine.busy || engine.phase == .searching }

    func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows: Bool) -> Bool {
        window.makeKeyAndOrderFront(nil)
        return true
    }

    /// Quitting in the middle: close the glasses' network and give the Mac its Wi-Fi back first.
    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        guard engine.busy else { return .terminateNow }
        Task {
            _ = try? await withDeadline(25) { await self.engine.stopAndWait() }
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

func menu() -> NSMenu {
    let bar = NSMenu(), item = NSMenuItem(), sub = NSMenu()
    sub.addItem(withTitle: L("Hide"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
    sub.addItem(withTitle: L("Close Window"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    sub.addItem(.separator())
    sub.addItem(withTitle: L("Quit Glasses Videos"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    item.submenu = sub
    bar.addItem(item)
    return bar
}

#if DEBUG
if CommandLine.arguments.contains("--selftest") { Task { @MainActor in await SelfTest.run() }; RunLoop.main.run() }
if let i = CommandLine.arguments.firstIndex(of: "--tokens-from") {
    // Says only whether the tokens in an APK are the saved ones, never what they are.
    let found = try? AppTokens.read(apk: URL(fileURLWithPath: CommandLine.arguments[i + 1])), saved = Store().tokens()
    print("found \(found != nil), same as the saved ones: hw \(found?.hw == saved?.hw), ar \(found?.ar == saved?.ar)")
    exit(0)
}
if let i = CommandLine.arguments.firstIndex(of: "--pictures") { MainActor.assumeIsolated { Pictures.draw(into: URL(fileURLWithPath: CommandLine.arguments[i + 1])) }; exit(0) }
#endif

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.setActivationPolicy(.regular)
app.mainMenu = menu()
app.run()
