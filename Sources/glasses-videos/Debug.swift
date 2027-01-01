#if DEBUG
import AppKit
import SwiftUI

/// Stand-in glasses that misbehave on order. Copies are real files in a temporary folder.
final class FakeGlasses: Glasses {
    var clips: [Clip] = []
    var connects: [Problem?] = []       // one per try; nil or none left: success
    var savesPerRound: [Int] = []       // how many files each round delivers; none left: all
    var throwsInRound: Set<Int> = []
    var damaged: Set<String> = []       // arrive at the right size but do not open
    var refuses: Set<String> = []       // the glasses refuse to delete these
    var sample = Data()
    var owned = true
    private(set) var deleted: [String] = [], rounds = 0, forgets = 0, tries = 0, earlyDeletes = 0
    var folder: URL!

    func connect(onLinked: @escaping () -> Void) async throws -> Listing {
        tries += 1
        if !connects.isEmpty, let p = connects.removeFirst() { throw p }
        if !owned { throw Problem.notOwner }
        onLinked()
        return Listing(clips: clips, battery: 77)
    }

    func put(_ c: Clip, _ folder: URL) {
        let data = damaged.contains(c.handle) ? Data(repeating: 7, count: sample.count) : sample
        try! data.write(to: folder.appendingPathComponent("Visor_20260101_000000_\(c.handle.prefix(6)).mp4"))
    }

    func copy(_ list: [Clip], to folder: URL, event: @escaping (ImportEvent) -> Void) async throws {
        rounds += 1
        event(.offline(true))
        let n = savesPerRound.isEmpty ? list.count : savesPerRound.removeFirst()
        for c in list.prefix(n) { event(.progress(handle: c.handle, asset: c.handle, got: c.size)); put(c, folder); event(.saved(handle: c.handle)) }
        event(.offline(false))
        if throwsInRound.contains(rounds) { throw Problem.other("the Wi-Fi link dropped") }
    }

    func delete(_ c: Clip) async throws -> Bool {
        if !clips.allSatisfy({ x in (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.contains { $0.contains(x.handle.prefix(6)) } == true }) { earlyDeletes += 1 }
        if refuses.contains(c.handle) { return false }
        clips.removeAll { $0 == c }
        deleted.append(c.handle)
        return true
    }

    func remaining() async throws -> Int { clips.count }
    func takeOwnership(step: @escaping (String) -> Void) async throws { owned = true }
    func forgetBond() { forgets += 1 }
    func disconnect() {}
}

@MainActor
enum SelfTest {
    static var failures = 0

    static func check(_ ok: Bool, _ what: String) { print("  \(ok ? "ok  " : "FAIL") \(what)"); if !ok { failures += 1 } }

    static func run() async {
        Log.enabled = false
        guard let path = ProcessInfo.processInfo.environment["SAMPLE_MP4"], let sample = FileManager.default.contents(atPath: path) else { print("SAMPLE_MP4 is not set"); exit(2) }

        func scene(_ name: String, count: Int = 3, already: Int = 0, delete: Bool = true, space: UInt64 = .max, _ setup: (FakeGlasses) -> Void = { _ in }) async -> (FakeGlasses, Engine, [String]) {
            print(name)
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("glasses-test-\(UUID().uuidString)")
            try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let g = FakeGlasses()
            g.sample = sample
            g.folder = folder
            g.clips = (0 ..< count).map { Clip(handle: String(format: "%06xabcdef", 0xA00000 + $0), date: Date(timeIntervalSince1970: 1_790_000_000 + Double($0)), size: UInt64(sample.count), isVideo: true) }
            for c in g.clips.prefix(already) { g.put(c, folder) }
            setup(g)
            final class Notes { var all: [String] = [] }
            let notes = Notes()
            let suite = "glasses-test-\(UUID().uuidString)"
            let d = UserDefaults(suiteName: suite)!
            defer { d.removePersistentDomain(forName: suite) }
            let e = Engine(glasses: g, folder: folder, defaults: d, pause: 0.01, freeSpace: { space }, backOnline: { true }, findPhones: { ["iPhone"] }) { _, t, _ in notes.all.append(t) }
            e.deleteAfter = delete
            e.start()
            await e.wait()
            return (g, e, notes.all)
        }
        func files(_ e: Engine) -> Int { ((try? FileManager.default.contentsOfDirectory(atPath: e.folder.path)) ?? []).count }

        var (g, e, notes) = await scene("1. two new, one copied before, deleting on", already: 1)
        check(e.phase == .done && e.copiedCount == 2 && files(e) == 3, "copied exactly the two new ones")
        check(g.deleted.count == 3 && g.earlyDeletes == 0 && e.left == 0, "glasses cleared, and only once everything was copied")
        check(notes == [L("Glasses found"), L("Done")], "notes: \(notes)")

        (g, e, _) = await scene("2. deleting off", delete: false)
        check(e.phase == .done && files(e) == 3 && g.deleted.isEmpty && e.left == 3, "copied, nothing deleted")

        (g, e, _) = await scene("3. nothing new, deleting off", already: 3, delete: false)
        check(e.phase == .done && g.rounds == 0 && g.deleted.isEmpty, "nothing copied or deleted")

        (g, e, notes) = await scene("4. not found twice, then the glasses forgot the Mac") { $0.connects = [.notFound, .notFound, .bondLost, .bondLost, nil] }
        check(e.phase == .done && g.tries >= 5 && g.forgets == 2 && files(e) == 3, "went on by itself")
        check(notes.filter { $0 == L("The glasses forgot this Mac") }.count == 1, "said so once")

        (g, e, _) = await scene("5. transfer breaks twice", count: 4) { $0.savesPerRound = [1, 0]; $0.throwsInRound = [1, 2] }
        check(e.phase == .done && g.rounds == 3 && files(e) == 4 && e.copiedCount == 4, "resumed and copied all four, each counted once")
        check(g.earlyDeletes == 0 && g.deleted.count == 4, "nothing deleted before the last file was here")

        (g, e, _) = await scene("6. one copy does not open") { $0.damaged = [$0.clips[1].handle] }
        check(e.phase == .done && g.deleted.count == 2 && e.left == 1 && e.states[g.clips[0].handle] == .doubtful, "that one stays on the glasses")

        (g, e, _) = await scene("7. glasses refuse one deletion") { $0.refuses = [$0.clips[0].handle] }
        check(e.phase == .done && e.left == 1 && g.deleted.count == 2, "reported as left")

        (g, e, _) = await scene("8. another device owns the glasses") { $0.owned = false }
        check(e.phase == .needsOwner && g.rounds == 0 && g.deleted.isEmpty && !g.owned, "asks, does not take them by itself")
        e.takeOwnership()
        await e.wait()
        check(e.phase == .done && files(e) == 3, "after the click it copies")

        (g, e, _) = await scene("9. nothing ever arrives") { $0.savesPerRound = Array(repeating: 0, count: 9) }
        if case .failed = e.phase { check(g.rounds == 5 && g.deleted.isEmpty, "stops after five rounds, deletes nothing") } else { check(false, "phase \(e.phase)") }

        (g, e, _) = await scene("10. no room on the Mac", space: 1000)
        if case .failed = e.phase { check(g.rounds == 0 && g.deleted.isEmpty, "stops before copying") } else { check(false, "phase \(e.phase)") }

        (g, e, _) = await scene("11. empty glasses", count: 0)
        check(e.phase == .done && e.left == 0 && g.rounds == 0, "done at once")

        (g, e, notes) = await scene("12. a Mac that was never set up") { $0.connects = [.notSetUp] }
        check(e.phase == .needsSetup && g.rounds == 0 && notes.isEmpty, "offers the setup, touches nothing")
        e.takeOwnership()
        await e.wait()
        check(e.phase == .done && files(e) == 3, "after the setup it copies")

        print("13. stopping while searching")
        let lost = FakeGlasses(); lost.connects = Array(repeating: .notFound, count: 100_000)
        let e2 = Engine(glasses: lost, folder: FileManager.default.temporaryDirectory, defaults: UserDefaults(suiteName: "glasses-test-x")!, pause: 0.01, backOnline: { true }, findPhones: { ["iPhone"] }) { _, _, _ in }
        e2.start()
        try? await Task.sleep(nanoseconds: 300_000_000)
        check(e2.slow && e2.phones == ["iPhone"], "hints appear")
        await e2.stopAndWait()
        check(e2.phase == .stopped && !e2.busy, "stops")

        print("14. words from the Bluetooth layer")
        check(RealGlasses.problem(from: "LE connect failed: Peer removed pairing information", linked: false) == .bondLost, "forgotten Mac")
        check(RealGlasses.problem(from: "Bluetooth is off", linked: false) == .bluetoothOff, "Bluetooth off")
        check(RealGlasses.problem(from: "timed out waiting for LE connection", linked: false) == .notFound, "no answer")

        print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}

@MainActor
enum Pictures {
    static func draw(into dir: URL) {
        _ = NSApplication.shared
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let now = Date(timeIntervalSince1970: 1_798_700_000)
        let sizes: [UInt64] = [82_182_637, 538_585_631, 443_557_283, 574_204_804, 377_238_316]
        let clips = sizes.enumerated().map { Clip(handle: "\($0.offset)00000", date: now.addingTimeInterval(-3000 * Double($0.offset)), size: $0.element, isVideo: true) }
        let h = clips.map(\.handle)
        shot(dir, "1-search") { $0.pose(.searching) }
        shot(dir, "2-search-slow") { $0.pose(.searching, slow: true, phones: ["My iPhone"]) }
        shot(dir, "3-forgot") { $0.pose(.searching, slow: true, bondLost: true) }
        shot(dir, "4-copying", dark: true) { $0.pose(.copying, step: L("Copying…"), clips: clips, states: [h[0]: .copied, h[1]: .copying(0.43), h[2]: .onGlasses, h[3]: .onGlasses, h[4]: .onGlasses], done: 313_000_000, total: 2_015_000_000, rate: 7_400_000, offline: true) }
        shot(dir, "5-done") { $0.pose(.done, clips: clips, states: Dictionary(uniqueKeysWithValues: h.map { ($0, .gone) }), copied: 5, copiedBytes: 2_015_000_000, left: 0) }
        shot(dir, "0-setup") { $0.pose(.needsSetup) }
        shot(dir, "6-owner") { $0.pose(.needsOwner) }
        shot(dir, "7-failed") { $0.pose(.failed(L("The Mac is short of space: %@ needed, plus 1 GB to spare. Everything is still on the glasses.", sizeText(2_015_000_000)))) }
    }

    static func shot(_ dir: URL, _ name: String, dark: Bool = false, _ set: (Engine) -> Void) {
        let e = Engine(glasses: FakeGlasses(), folder: dir, defaults: UserDefaults(suiteName: "glasses-test-x")!) { _, _, _ in }
        set(e)
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 620), styleMask: [.titled], backing: .buffered, defer: false)
        w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let v = NSHostingView(rootView: MainView(engine: e, thumbs: Thumbnails(), login: {}))
        w.contentView = v
        v.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
        v.cacheDisplay(in: v.bounds, to: rep)
        try! rep.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent("\(name).png"))
    }
}
#endif
