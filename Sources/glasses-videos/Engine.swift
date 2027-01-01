import AVFoundation
import Foundation
import ImageIO

enum Phase: Equatable {
    case searching
    case reading
    case copying
    case cleaning
    case finishing
    case done
    case needsSetup
    case needsOwner
    case takingOwner
    case needsLogin(String)
    case failed(String)
    case stopped
}

/// What a card on the screen is about: news, the end of the job, or something the person has to do.
enum Tone { case news, done, attention }

enum ClipState: Equatable {
    case onGlasses
    case copying(Double)
    case copied
    case gone
    case doubtful
}

/// Finds the glasses, copies what the Mac lacks, checks the copies, then clears the glasses. Starts over by itself
/// after any interruption: each round reads the list anew and compares it with the folder.
@MainActor
final class Engine: ObservableObject {
    @Published private(set) var phase: Phase = .stopped
    @Published private(set) var step = ""
    @Published private(set) var clips: [Clip] = []
    @Published private(set) var states: [String: ClipState] = [:]
    @Published private(set) var battery: Int?
    @Published private(set) var offline = false
    @Published private(set) var linked = false
    @Published private(set) var slow = false
    @Published private(set) var bondLost = false
    @Published private(set) var phones: [String] = []
    @Published private(set) var doneBytes: UInt64 = 0
    @Published private(set) var totalBytes: UInt64 = 0
    @Published private(set) var rate: Double?
    /// What the current round copies, in words: "2 videos".
    @Published private(set) var roundText = ""
    @Published private(set) var copiedCount = 0
    @Published private(set) var copiedBytes: UInt64 = 0
    @Published private(set) var left: Int?
    /// Off until the person ticks the box.
    @Published var deleteAfter: Bool { didSet { defaults.set(deleteAfter, forKey: "deleteAfterCopying") } }

    let folder: URL
    let glasses: Glasses
    private let defaults: UserDefaults
    private let notify: (Tone, String, String) -> Void
    private let freeSpace: () -> UInt64
    private let backOnline: () async -> Bool
    private let findPhones: () -> [String]
    private let pause: Double
    private var task: Task<Void, Never>?
    private var activity: NSObjectProtocol?
    private var assetBytes: [String: UInt64] = [:]
    private var firstByte: Date?
    private var wentOffline = false
    private var returning: Task<Bool, Never>?
    private var lastTick = Date.distantPast
    /// Where each copied clip lies, so that drawing the list does not read the disk.
    @Published private(set) var files: [String: URL] = [:]

    init(glasses: Glasses, folder: URL, defaults: UserDefaults = .standard, pause: Double = 1,
         freeSpace: (() -> UInt64)? = nil, backOnline: @escaping () async -> Bool = HomeWifi.waitUntilBack,
         findPhones: @escaping () -> [String] = Nearby.phones, notify: @escaping (Tone, String, String) -> Void) {
        self.glasses = glasses
        self.folder = folder
        self.defaults = defaults
        self.pause = pause
        self.backOnline = backOnline
        self.findPhones = findPhones
        self.notify = notify
        self.freeSpace = freeSpace ?? {
            let v = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            return UInt64(max(0, v?.volumeAvailableCapacityForImportantUsage ?? 0))
        }
        deleteAfter = defaults.bool(forKey: "deleteAfterCopying")
    }

    var busy: Bool { task != nil }

    // MARK: what the buttons do

    func start() { launch { try await self.offload() } }

    func takeOwnership() {
        launch {
            self.phase = .takingOwner
            self.step = L("Checking the Meta login…")
            try await self.glasses.takeOwnership { line in Task { @MainActor in if self.phase == .takingOwner { self.step = line } } }
            try await self.offload()
        }
    }

    func stop() { task?.cancel() }

    func stopAndWait() async { task?.cancel(); await task?.value }

    func wait() async { await task?.value }

    private func launch(_ body: @escaping () async throws -> Void) {
        guard task == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Copying videos from the glasses")
        copiedCount = 0; copiedBytes = 0; left = nil; bondLost = false; phones = []; clips = []; states = [:]; files = [:]
        task = Task {
            do { try await body() } catch { self.fail(error) }
            self.glasses.disconnect()
            await self.finishReturning()
            if let a = self.activity { ProcessInfo.processInfo.endActivity(a) }
            self.activity = nil
            self.task = nil
        }
    }

    private func fail(_ error: Error) {
        Log.write("stopped: \(error)")
        if error is CancellationError || Task.isCancelled { phase = .stopped; return }
        switch error as? Problem {
        case .notOwner: phase = .needsOwner; notify(.attention, L("One click needed"), L("The glasses belong to another device. Give them back to this Mac in the app's window."))
        case .notSetUp: phase = .needsSetup
        case .loginNeeded(let why): phase = .needsLogin(why); notify(.attention, L("Meta login needed"), why)
        case .bluetoothOff: failed(L("Bluetooth is off on this Mac. Turn it on and click Try again."))
        case .bluetoothDenied: failed(L("This app may not use Bluetooth. Allow it in System Settings → Privacy & Security → Bluetooth."))
        case .noInternet: failed(L("No internet. It is needed only to link the glasses to this Mac."))
        case .other(let text): failed(text)
        case .notFound, .bondLost, nil: failed(L("The link to the glasses broke off: %@", "\(error)"))
        }
    }

    private func failed(_ text: String) { phase = .failed(text); notify(.attention, L("It did not work"), text) }

    // MARK: the whole job

    private func offload() async throws {
        var emptyRounds = 0, announced = false
        while true {
            let listing = try await find()
            battery = listing.battery ?? battery
            merge(listing.clips)
            let missing = listing.clips.filter { copy(of: $0) == nil }
            if missing.isEmpty {
                try await clear(listing.clips)
                break
            }
            let need = missing.reduce(UInt64(0)) { $0 + $1.total }
            guard freeSpace() > need + 1_000_000_000 else {
                throw Problem.other(L("The Mac is short of space: %@ needed, plus 1 GB to spare. Everything is still on the glasses.", sizeText(need)))
            }
            if !announced { announced = true; notify(.news, L("Glasses found"), L("Copying %@, %@. The Mac will be offline for a while.", countText(missing), sizeText(need))) }
            let before = copiedCount
            await dropReturning()
            try await copyRound(missing, need)
            startReturning()
            emptyRounds = copiedCount == before ? emptyRounds + 1 : 0
            if emptyRounds >= 5 { throw Problem.other(L("Five tries in a row copied nothing. Everything is still on the glasses. Bring them closer to the Mac, check their battery, and check System Settings → Privacy & Security → Local Network → Glasses Videos.")) }
            if !deleteAfter, listing.clips.allSatisfy({ copy(of: $0) != nil }) { left = listing.clips.count; break }
        }
        if wentOffline {
            phase = .finishing
            step = L("Putting the Mac back online…")
            await finishReturning()
        }
        phase = .done
        let tail = left.map { $0 == 0 ? L("The glasses are empty.") : L("Left on the glasses: %d.", $0) } ?? ""
        notify(.done, L("Done"), copiedCount == 0 ? L("Nothing new. %@", tail) : L("Copied: %d, %@. %@", copiedCount, sizeText(copiedBytes), tail))
    }

    // The Mac's own Wi-Fi comes back while the glasses are being cleared; a new copying round calls that off.

    private func startReturning() {
        guard wentOffline, returning == nil else { return }
        let back = backOnline
        returning = Task { await back() }
    }

    private func dropReturning() async {
        returning?.cancel()
        _ = await returning?.value
        returning = nil
    }

    private func finishReturning() async {
        startReturning()
        if let r = returning, !(await r.value) { Log.write("the Mac is still offline") }
        returning = nil
        wentOffline = false
        offline = false
    }

    /// One try after another until the glasses answer.
    private func find() async throws -> Listing {
        phase = .searching
        step = ""
        linked = false
        slow = false
        let hints = Task {
            try await Task.sleep(nanoseconds: UInt64(6 * pause * 1_000_000_000))
            while true {
                self.slow = true
                let look = self.findPhones
                let seen = await Task.detached { look() }.value
                try Task.checkCancellation()
                self.phones = seen
                try await Task.sleep(nanoseconds: UInt64(10 * pause * 1_000_000_000))
            }
        }
        defer { hints.cancel() }
        while true {
            try Task.checkCancellation()
            do {
                let listing = try await glasses.connect { Task { @MainActor in if self.phase == .searching { self.linked = true } } }
                phase = .reading
                bondLost = false
                return listing
            } catch Problem.notFound {
                linked = false
            } catch Problem.bondLost {
                linked = false
                glasses.forgetBond()
                if !bondLost { bondLost = true; slow = true; notify(.attention, L("The glasses forgot this Mac"), L("Fold the arms, hold the capture button until the light blinks blue, then open them.")) }
            }
            try await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000))
        }
    }

    private func merge(_ list: [Clip]) {
        let now = Set(list.map(\.handle))
        for c in clips where !now.contains(c.handle) { states[c.handle] = .gone }
        clips = (list + clips.filter { !now.contains($0.handle) }).sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        for c in list { files[c.handle] = copy(of: c); states[c.handle] = files[c.handle] == nil ? .onGlasses : .copied }
    }

    private func copyRound(_ missing: [Clip], _ need: UInt64) async throws {
        phase = .copying
        step = L("Getting the glasses ready…")
        roundText = countText(missing)
        assetBytes = [:]; firstByte = nil; rate = nil; doneBytes = 0; totalBytes = need
        do {
            try await glasses.copy(missing, to: folder) { event in Task { @MainActor in self.take(event, missing) } }
        } catch {
            try Task.checkCancellation()
            Log.write("copying interrupted: \(error)")
        }
        try Task.checkCancellation()
        // Believe the folder, not the events: a file counts when it is there at the exact size.
        for c in missing {
            files[c.handle] = copy(of: c)
            if files[c.handle] != nil { copiedCount += 1; copiedBytes += c.total; states[c.handle] = .copied } else { states[c.handle] = .onGlasses }
        }
    }

    private func take(_ event: ImportEvent, _ missing: [Clip]) {
        switch event {
        case .step(let text): if phase == .copying { step = text }
        case .offline(let on): offline = on; if on { wentOffline = true }
        case .saved(let handle): if phase == .copying { states[handle] = .copied; files[handle] = missing.first { $0.handle == handle }.flatMap(copy(of:)) }
        case .progress(let handle, let asset, let got):
            guard phase == .copying, let clip = missing.first(where: { $0.handle == handle }) else { return }
            if firstByte == nil { firstByte = Date() }
            assetBytes[asset] = got
            guard Date().timeIntervalSince(lastTick) > 0.2 || got >= clip.size else { return }
            lastTick = Date()
            doneBytes = min(totalBytes, assetBytes.values.reduce(0, +))
            let seconds = Date().timeIntervalSince(firstByte!)
            rate = seconds > 1 ? Double(doneBytes) / seconds : nil
            if states[handle] != .copied, got > 500_000 { states[handle] = .copying(min(1, Double(got) / Double(max(1, clip.size)))) }
        }
    }

    /// Deletes from the glasses only what has a copy on this Mac at the exact size that also opens.
    private func clear(_ list: [Clip]) async throws {
        left = list.count
        guard deleteAfter, !list.isEmpty else { return }
        phase = .cleaning
        for (n, clip) in list.enumerated() {
            try Task.checkCancellation()
            step = L("%d of %d", n + 1, list.count)
            guard deleteAfter else { break }
            guard let file = copy(of: clip), await Engine.opens(file, video: clip.isVideo) else {
                states[clip.handle] = .doubtful
                Log.write("kept on the glasses, the copy does not open: \(clip.handle.prefix(8))")
                continue
            }
            // A link lost here ends the job with a message; what was not deleted stays for the next run.
            if try await glasses.delete(clip) { states[clip.handle] = .gone; Log.write("deleted from the glasses: \(clip.handle.prefix(8))") }
        }
        left = (try? await glasses.remaining()) ?? list.filter { states[$0.handle] != .gone }.count
    }

    // MARK: the copies

    /// The file of this clip on the Mac, if it is there at exactly the size the glasses report.
    func copy(of clip: Clip) -> URL? {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        func find(_ mark: String, _ size: UInt64) -> URL? {
            files.first { f in f.lastPathComponent.contains(mark) && (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 } == Int(size) }
        }
        let tag = "_\(clip.handle.prefix(6))"
        guard let main = find(tag + ".", clip.size) else { return nil }
        if let motion = clip.motionSize, find(tag + "_live.", motion) == nil { return nil }
        return main
    }

    nonisolated static func opens(_ file: URL, video: Bool) async -> Bool {
        if !video {
            guard let s = CGImageSourceCreateWithURL(file as CFURL, nil) else { return false }
            return CGImageSourceGetCount(s) > 0 && CGImageSourceCopyPropertiesAtIndex(s, 0, nil) != nil
        }
        let asset = AVURLAsset(url: file)
        guard let (playable, duration) = try? await asset.load(.isPlayable, .duration), playable, duration.seconds > 0 else { return false }
        // The first and last moments must decode, so a file with a broken end is not taken for a good one.
        let g = AVAssetImageGenerator(asset: asset)
        g.maximumSize = CGSize(width: 160, height: 160)
        g.requestedTimeToleranceBefore = CMTime(seconds: 2, preferredTimescale: 600)
        g.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)
        for t in [0, max(0, duration.seconds - 0.5)] {
            guard (try? await g.image(at: CMTime(seconds: t, preferredTimescale: 600))) != nil else { return false }
        }
        return true
    }

    #if DEBUG
    /// Puts the window into a given state, for pictures of it.
    func pose(_ p: Phase, step: String = "", clips: [Clip] = [], states: [String: ClipState] = [:], slow: Bool = false, bondLost: Bool = false,
              phones: [String] = [], done: UInt64 = 0, total: UInt64 = 0, rate: Double? = nil, copied: Int = 0, copiedBytes: UInt64 = 0, left: Int? = nil, offline: Bool = false) {
        phase = p; self.step = step; self.clips = clips; self.states = states; self.slow = slow; self.bondLost = bondLost; self.phones = phones
        doneBytes = done; totalBytes = total; self.rate = rate; copiedCount = copied; self.copiedBytes = copiedBytes; self.left = left; self.offline = offline; battery = 82; roundText = countText(clips)
    }
    #endif
}

// MARK: words

func sizeText(_ bytes: UInt64) -> String {
    let mb = Double(bytes) / 1_000_000
    if mb >= 1000 { return L("%.1f GB", mb / 1000) }
    return L("%d MB", max(1, Int(mb.rounded())))
}

func countText(_ clips: [Clip]) -> String {
    let n = clips.count
    if clips.allSatisfy(\.isVideo) { return n == 1 ? L("1 video") : L("%d videos", n) }
    return n == 1 ? L("1 file") : L("%d files", n)
}

func timeText(_ seconds: Double) -> String {
    let s = Int(seconds.rounded(.up))
    return s < 60 ? L("%d s", max(1, s)) : L("%d min %d s", s / 60, s % 60)
}
