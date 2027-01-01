import CoreBluetooth
import Foundation
import IOBluetooth
import VisorKit

/// One video or photo on the glasses.
struct Clip: Identifiable, Equatable {
    let handle: String
    let date: Date?
    let size: UInt64
    let isVideo: Bool
    /// The size of a live photo's clip.
    var motionSize: UInt64?
    var id: String { handle }
    var total: UInt64 { size + (motionSize ?? 0) }
}

struct Listing {
    let clips: [Clip]
    let battery: Int?
}

/// Why the glasses could not be used, in terms of what the person has to do.
enum Problem: Error, Equatable {
    case notFound
    case bondLost
    case notOwner
    /// This Mac has never owned glasses.
    case notSetUp
    case bluetoothOff
    case bluetoothDenied
    case loginNeeded(String)
    case noInternet
    case other(String)
}

enum ImportEvent {
    case step(String)
    case progress(handle: String, asset: String, got: UInt64)
    case saved(handle: String)
    case offline(Bool)
}

/// What the engine needs from the glasses. `RealGlasses` talks to them; the self-test uses a stand-in.
protocol Glasses: AnyObject {
    /// One bounded try: throws `.notFound` when the glasses do not answer.
    func connect(onLinked: @escaping () -> Void) async throws -> Listing
    func copy(_ clips: [Clip], to folder: URL, event: @escaping (ImportEvent) -> Void) async throws
    func delete(_ clip: Clip) async throws -> Bool
    func remaining() async throws -> Int
    func takeOwnership(step: @escaping (String) -> Void) async throws
    func forgetBond()
    func disconnect()
}

final class Flag {
    private let lock = NSLock()
    private var on = false
    var value: Bool { lock.withLock { on } }
    func set() { lock.withLock { on = true } }
}

/// ~/Library/Logs/Glasses Videos.log
enum Log {
    static let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Glasses Videos.log")
    private static let queue = DispatchQueue(label: "log")
    private static let stamp: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"; f.locale = Locale(identifier: "en_US_POSIX"); return f }()

    static var enabled = true

    static func write(_ text: String) {
        guard enabled else { return }
        let line = Data("\(stamp.string(from: Date())) \(text)\n".utf8)
        queue.async {
            if let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber, size.intValue > 5_000_000 {
                try? FileManager.default.removeItem(at: file)
            }
            if let h = try? FileHandle(forWritingTo: file) {
                _ = try? h.seekToEnd(); try? h.write(contentsOf: line); try? h.close()
            } else { try? line.write(to: file) }
        }
    }
}

final class RealGlasses: Glasses {
    private let store = Store()
    private var session: GlassesSession?
    private var captures: [String: Capture] = [:]
    private var attempts = 0
    /// 5 GHz first: several times faster. A round that breaks off goes one step down; the step that worked is kept for a day.
    private var radio = RealGlasses.rememberedRadio()

    private static func rememberedRadio() -> SoftApRadio {
        let d = UserDefaults.standard
        guard let at = d.object(forKey: "radioSince") as? Date, abs(at.timeIntervalSinceNow) < 86_400 else { return .fast }
        return d.string(forKey: "radio").flatMap(SoftApRadio.init(rawValue:)) ?? .fast
    }

    func disconnect() {
        session?.close()
        session = nil
    }

    // MARK: connecting

    /// Opens a session. Awake glasses link up in under a second; dozing ones were seen to take 23 s, so a try lasts 35 s:
    /// macOS keeps listening all that time and links up the moment they answer.
    private func open(key: OwnerKey?, onLinked: @escaping () -> Void) async throws -> GlassesSession {
        disconnect()
        attempts += 1
        // The saved identifier is the fast way. Every fourth try looks around instead, in case it has changed.
        let id = attempts % 4 == 0 ? nil : store.leIdentifier()
        let t = LeTransport(identifier: id, scanSeconds: 12)
        let s = GlassesSession(transport: t, ownerKey: key)
        let linked = Flag()
        t.log = { line in
            Log.write("le: \(line)")
            if line.hasPrefix("LE connected") { linked.set(); onLinked() }
        }
        s.log = { Log.write("session: \($0)") }
        session = s
        let watchdog = Task {
            try? await Task.sleep(nanoseconds: (id == nil ? 14 : 35) * 1_000_000_000)
            if Task.isCancelled { return }
            if !linked.value { s.close(); return }
            // Linked: macOS may be asking about pairing. Leave time for the answer, not forever.
            try? await Task.sleep(nanoseconds: 80 * 1_000_000_000)
            if !Task.isCancelled { s.close() }
        }
        defer { watchdog.cancel() }
        do {
            try await withTaskCancellationHandler {
                if key == nil { try await s.openBare() } else { try await s.open() }
            } onCancel: { s.close() }
            if let trust = s.trustResult, !trust.complete { throw Problem.notOwner }
        } catch {
            disconnect()
            try Task.checkCancellation()
            Log.write("open failed: \(error)")
            if let trust = s.trustResult, !trust.complete { throw Problem.notOwner }
            throw RealGlasses.problem(from: "\(error)", linked: linked.value)
        }
        if let found = t.peripheralIdentifier, found != store.leIdentifier() { store.saveLeIdentifier(found) }
        return s
    }

    static func problem(from text: String, linked: Bool) -> Problem {
        if text.contains("Peer removed pairing information") { return .bondLost }
        if text.contains("may not use Bluetooth") || text.contains("unauthorized") { return .bluetoothDenied }
        if text.contains("Bluetooth is off") { return .bluetoothOff }
        return .notFound
    }

    func connect(onLinked: @escaping () -> Void) async throws -> Listing {
        guard store.bundle() != nil, let key = try? store.ownerKey() else { throw Problem.notSetUp }
        let s = try await open(key: key, onLinked: onLinked)
        do {
            let list = try await s.listCaptures().filter(\.isMedia)
            captures = Dictionary(list.map { ($0.handle, $0) }, uniquingKeysWith: { a, _ in a })
            let battery = (try? await withDeadline(4) { try await s.readStatus() })??.batteryPercent
            let clips = list.compactMap { c in
                c.main.map { Clip(handle: c.handle, date: c.takenAt, size: $0.size, isVideo: c.type == .video, motionSize: c.motion?.size) }
            }
            return Listing(clips: clips.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }, battery: battery)
        } catch {
            disconnect()
            try Task.checkCancellation()
            Log.write("listing failed: \(error)")
            throw Problem.notFound
        }
    }

    /// The glasses forgot this Mac: drop the dead record on this side too, or macOS keeps offering it.
    func forgetBond() {
        store.forgetLeIdentifier()
        let mine = store.bundle()?.address.lowercased().replacingOccurrences(of: ":", with: "-") ?? ""
        let paired = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        let remove = Selector(("remove"))
        for d in paired where !mine.isEmpty && d.addressString?.lowercased() == mine && d.responds(to: remove) {
            Log.write("forgetting the dead Bluetooth record of \(d.name ?? "?")")
            d.perform(remove)
        }
    }

    // MARK: copying and deleting

    func copy(_ clips: [Clip], to folder: URL, event: @escaping (ImportEvent) -> Void) async throws {
        guard let s = session, let key = try? store.ownerKey() else { throw Problem.notFound }
        var options = MediaImport.Options(output: folder)
        options.country = Locale.current.region?.identifier ?? "US"
        options.maxSeconds = 90 * 60
        options.radio = radio
        let job = MediaImport(bluetooth: s, ownerKey: key, captures: clips.compactMap { captures[$0.handle] }, options: options) { line in
            Log.write("import: \(line)")
            if line.hasPrefix("Asking the glasses to host") { event(.step(L("The glasses turn on their Wi-Fi…"))) }
            if line.hasPrefix("The glasses host") { event(.step(L("The Mac joins the glasses' Wi-Fi…"))) }
            if line.hasPrefix("Connected over Wi-Fi") { event(.step(L("Copying…"))) }
        }
        job.onProgress = { handle, asset, got, _ in event(.progress(handle: handle, asset: asset, got: got)) }
        job.onSaved = { [store] saved in
            store.markImported(saved.capture.handle, files: saved.files.map(\.lastPathComponent))
            event(.saved(handle: saved.capture.handle))
        }
        job.onOffline = { event(.offline($0)) }
        defer {
            disconnect()
            HomeWifi.forgetGlassesNetworks()
            if job.saved.count >= clips.count {
                if radio != .fast, UserDefaults.standard.string(forKey: "radio") != radio.rawValue || RealGlasses.rememberedRadio() == .fast {
                    UserDefaults.standard.set(radio.rawValue, forKey: "radio")
                    UserDefaults.standard.set(Date(), forKey: "radioSince")
                }
            } else if !Task.isCancelled, radio != .slow {
                Log.write("the round broke off on \(radio.rawValue), next: \(radio.next.rawValue)")
                radio = radio.next
            }
        }
        try await job.run()
    }

    func delete(_ clip: Clip) async throws -> Bool {
        guard let s = session else { throw Problem.notFound }
        return try await s.deleteCapture(clip.handle)
    }

    func remaining() async throws -> Int {
        guard let s = session else { throw Problem.notFound }
        return try await s.listCaptures().filter(\.isMedia).count
    }

    // MARK: ownership

    func takeOwnership(step: @escaping (String) -> Void) async throws {
        let tokens: MetaAppTokens
        if let saved = store.tokens() { tokens = saved } else {
            step(L("Downloading what the Meta login needs (70 MB, only once)…"))
            do { tokens = try await AppTokens.fetch() } catch {
                try Task.checkCancellation()
                Log.write("fetching the app tokens failed: \(error)")
                throw error is URLError ? Problem.noInternet : error
            }
            try store.saveTokens(tokens)
        }
        guard let login = store.frla() else { throw Problem.loginNeeded(L("This Mac has no Meta login yet.")) }
        let key = try store.ownerKeyOrNew()
        step(L("Checking the Meta login…"))
        let userToken: String
        do { userToken = try await MetaLogin.exchangeFrla(login, tokens: tokens) } catch let e as TokenError {
            Log.write("login refused: \(e)")
            throw Problem.loginNeeded(L("Meta no longer accepts the saved login."))
        } catch { throw error is URLError ? Problem.noInternet : Problem.other("\(error)") }
        step(L("Looking for the glasses…"))
        var opened: GlassesSession?
        while opened == nil {
            try Task.checkCancellation()
            do { opened = try await open(key: nil) { step(L("The glasses answer, linking them to this Mac…")) } } catch Problem.bondLost { forgetBond() } catch Problem.notFound { step(L("Cannot see the glasses. The light has to blink blue.")) }
        }
        guard let s = opened, let connection = s.connection else { throw Problem.notFound }
        defer { disconnect() }
        let old = store.bundle()
        let flow = IdentityFlow(connection: connection)
        flow.log = { Log.write("identity: \($0)") }
        let backend = PairingBackend(userToken: userToken, tokens: tokens)
        do {
            let final = try await flow.changeOwner(backend: backend, appPubkey: key.publicKey64, onlySerial: old?.serial) { line in
                Log.write("owner: \(line)")
                if line.hasPrefix("start change owner") { step(L("If the glasses wait, press the capture button once.")) }
            }
            let serial = final.info["serial"] as? String ?? old?.serial ?? ""
            let user = (final.info["user_id"] as? String) ?? (final.info["user_id"] as? NSNumber).map { "\($0)" } ?? ""
            let address = old?.address ?? PairedGlasses.all().first?.address ?? ""
            try store.saveBundle(Store.Bundle(serial: serial, userId: user, address: address, pairedAt: Date()))
        } catch {
            try Task.checkCancellation()
            Log.write("change of owner failed: \(error)")
            if "\(error)".contains("these are other glasses") { throw Problem.other(L("These are someone else's glasses, so they were left alone. Bring yours closer.")) }
            throw error is URLError ? Problem.noInternet : Problem.other(L("The glasses could not be linked: %@", "\(error)"))
        }
    }
}

/// The Mac's own network around an import.
enum HomeWifi {
    static func online() async -> Bool {
        var r = URLRequest(url: URL(string: "https://www.apple.com/library/test/success.html")!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        r.httpMethod = "HEAD"
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        return ((try? await session.data(for: r))?.1 as? HTTPURLResponse)?.statusCode == 200
    }

    /// macOS normally rejoins by itself. If it does not, switch Wi-Fi off and on once.
    static func waitUntilBack() async -> Bool {
        for round in 0 ..< 2 {
            for _ in 0 ..< 10 {
                if Task.isCancelled { return false }
                if await online() { return true }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
            if round == 0, !Task.isCancelled {
                Log.write("Wi-Fi did not come back, switching it off and on")
                let i = MacWifi.interface()
                run(["-setairportpower", i, "off"])
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                run(["-setairportpower", i, "on"])
            }
        }
        return false
    }

    /// Every import leaves a one-time "Visor-Mac-…" network in the Mac's list of known networks.
    static func forgetGlassesNetworks() {
        let i = MacWifi.interface()
        for line in run(["-listpreferredwirelessnetworks", i]).split(separator: "\n") {
            let name = line.trimmingCharacters(in: .whitespaces)
            if name.range(of: "^Visor-Mac-[0-9a-f]{4}$", options: .regularExpression) != nil { run(["-removepreferredwirelessnetwork", i, name]) }
        }
    }

    @discardableResult
    static func run(_ args: [String], tool: String = "/usr/sbin/networksetup") -> String {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

/// Phones near the Mac with Bluetooth on: the usual reason the glasses do not answer it.
enum Nearby {
    static func phones() -> [String] {
        let text = HomeWifi.run(["SPBluetoothDataType", "-json"], tool: "/usr/sbin/system_profiler")
        guard let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let info = (root["SPBluetoothDataType"] as? [[String: Any]])?.first else { return [] }
        var names: [String] = []
        for key in ["device_connected", "device_not_connected"] {
            for entry in info[key] as? [[String: Any]] ?? [] {
                for (name, value) in entry {
                    guard let d = value as? [String: Any], d["device_rssi"] != nil, d["device_vendorID"] as? String != "0x01AB" else { continue }
                    let kind = d["device_minorType"] as? String ?? ""
                    if kind.isEmpty || kind.lowercased().contains("phone") && !kind.lowercased().contains("head") { names.append(name) }
                }
            }
        }
        return names
    }
}
