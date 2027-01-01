import AppKit
import QuickLookThumbnailing
import SwiftUI

/// Small pictures of the files already on the Mac.
@MainActor
final class Thumbnails: ObservableObject {
    @Published private(set) var images: [String: NSImage] = [:]
    private var asked: Set<String> = []

    func want(_ clip: Clip, _ file: URL?) {
        guard let file, !asked.contains(clip.handle) else { return }
        asked.insert(clip.handle)
        let r = QLThumbnailGenerator.Request(fileAt: file, size: CGSize(width: 64, height: 64), scale: 2, representationTypes: .thumbnail)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: r) { rep, _ in
            guard let image = rep?.nsImage else { return }
            Task { @MainActor in self.images[clip.handle] = image }
        }
    }
}

struct MainView: View {
    @ObservedObject var engine: Engine
    @ObservedObject var thumbs: Thumbnails
    let login: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header.padding(.horizontal, 28).padding(.top, 26).padding(.bottom, 18)
            Divider()
            middle.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer.padding(.horizontal, 18).padding(.vertical, 12)
        }
        .frame(minWidth: 500, idealWidth: 520, minHeight: 560, idealHeight: 620)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: top

    private var header: some View {
        VStack(spacing: 10) {
            ZStack {
                Circle().fill(tint.opacity(0.14))
                Image(systemName: symbol).font(.system(size: 34, weight: .medium)).foregroundStyle(tint)
            }
            .frame(width: 78, height: 78)
            Text(title).font(.title2.weight(.semibold)).multilineTextAlignment(.center)
            if !subtitle.isEmpty { Text(subtitle).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true) }
            if engine.phase == .copying {
                ProgressView(value: Double(engine.doneBytes), total: Double(max(1, engine.totalBytes)))
                Text(progressText).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            } else if working {
                ProgressView().progressViewStyle(.linear)
            }
            buttons
        }
        .frame(maxWidth: .infinity)
    }

    private var working: Bool { [.searching, .reading, .cleaning, .finishing, .takingOwner].contains(engine.phase) }

    private var title: String {
        switch engine.phase {
        case .searching: return engine.linked ? L("The glasses answer…") : engine.bondLost ? L("The glasses forgot this Mac") : engine.clips.isEmpty ? L("Looking for the glasses…") : L("Connecting to the glasses again…")
        case .reading: return L("Reading what is on the glasses")
        case .copying: return L("Copying %@", engine.roundText)
        case .cleaning: return L("Checking the copies and clearing the glasses")
        case .finishing: return L("Almost done")
        case .done: return engine.copiedCount == 0 ? L("No new videos") : L("Done! Copied: %d", engine.copiedCount)
        case .needsSetup: return L("Link your glasses to this Mac")
        case .needsOwner: return L("The glasses belong to another device")
        case .takingOwner: return L("Linking the glasses to this Mac")
        case .needsLogin: return L("Meta login needed")
        case .failed: return L("It did not work")
        case .stopped: return L("Stopped")
        }
    }

    private var subtitle: String {
        switch engine.phase {
        case .searching:
            if engine.linked { return L("If the Mac asks about a connection, click Connect.") }
            return engine.bondLost ? L("Fold the arms, hold the capture button until the light blinks blue, then open them.") : L("Keep the glasses next to the Mac with the arms open.")
        case .copying: return engine.offline ? engine.step + " " + L("The Mac is offline meanwhile.") : engine.step
        case .cleaning, .finishing, .takingOwner: return engine.step
        case .done:
            var parts: [String] = []
            if engine.copiedCount > 0 { parts.append(sizeText(engine.copiedBytes)) }
            if let n = engine.left { parts.append(n == 0 ? L("the glasses are empty") : L("left on the glasses: %d", n)) }
            return parts.joined(separator: ", ")
        case .needsOwner: return L("Most likely the Meta AI app on a phone took them. Once they are back on this Mac, they stop working in Meta AI until you add them there again. The videos on the glasses stay as they are.")
        case .needsSetup: return L("This is needed once. You log in to Meta, and this Mac becomes the owner of the glasses. They stop working in the Meta AI app on your phone until you add them there again. The videos on the glasses stay as they are.")
        case .needsLogin(let why): return why + " " + L("A login window opens. Only Meta sees your password.")
        case .failed(let text): return text
        case .stopped: return L("What was not copied is still on the glasses.")
        case .reading: return ""
        }
    }

    private var symbol: String {
        switch engine.phase {
        case .done: return "checkmark"
        case .failed: return "exclamationmark.triangle"
        case .needsSetup, .needsOwner, .takingOwner: return "link"
        case .needsLogin: return "person.crop.circle"
        case .copying: return "arrow.down"
        case .cleaning: return "sparkles"
        default: return "eyeglasses"
        }
    }

    private var tint: Color {
        switch engine.phase {
        case .done: return .green
        case .failed, .needsOwner, .needsLogin: return .orange
        case .searching: return engine.bondLost ? .orange : .accentColor
        default: return .accentColor
        }
    }

    private var progressText: String {
        var parts = [L("%@ of %@", sizeText(engine.doneBytes), sizeText(engine.totalBytes))]
        if let r = engine.rate, r > 100_000 {
            parts.append(L("%.1f MB/s", r / 1_000_000))
            if engine.totalBytes > engine.doneBytes { parts.append(L("%@ left", timeText(Double(engine.totalBytes - engine.doneBytes) / r))) }
        }
        return parts.joined(separator: "  ·  ")
    }

    @ViewBuilder private var buttons: some View {
        switch engine.phase {
        case .done:
            HStack {
                Button(L("Open Folder")) { open(engine.folder) }.buttonStyle(.borderedProminent)
                Button(L("Check Again")) { engine.start() }.disabled(engine.busy)
            }.controlSize(.large)
        case .stopped: Button(L("Copy Videos")) { engine.start() }.buttonStyle(.borderedProminent).controlSize(.large).disabled(engine.busy)
        case .failed:
            HStack {
                Button(L("Try Again")) { engine.start() }.buttonStyle(.borderedProminent).disabled(engine.busy)
                Button(L("Log")) { open(Log.file) }
            }.controlSize(.large)
        case .needsSetup: Button(L("Set Up")) { engine.takeOwnership() }.buttonStyle(.borderedProminent).controlSize(.large).disabled(engine.busy)
        case .needsOwner: Button(L("Give the glasses back to this Mac")) { engine.takeOwnership() }.buttonStyle(.borderedProminent).controlSize(.large).disabled(engine.busy)
        case .needsLogin: Button(L("Log in to Meta")) { login() }.buttonStyle(.borderedProminent).controlSize(.large).disabled(engine.busy)
        default: EmptyView()
        }
    }

    // MARK: middle

    @ViewBuilder private var middle: some View {
        if engine.phase == .searching && (engine.clips.isEmpty || engine.slow) || engine.phase == .takingOwner {
            help
        } else if engine.clips.isEmpty {
            Text(engine.phase == .done ? L("There is nothing on the glasses.") : "").foregroundStyle(.tertiary)
        } else {
            ScrollView { LazyVStack(spacing: 0) { ForEach(engine.clips) { row($0) } }.padding(.vertical, 6) }
        }
    }

    private var help: some View {
        VStack(alignment: .leading, spacing: 16) {
            tip(1, L("Put the glasses next to the Mac"), L("Take them out and open the arms. They can answer from the charging case too."), strong: false)
            tip(2, L("Not found? Turn off Bluetooth on the phone"), L("In Settings → Bluetooth. Control Center is not enough: it does not turn it off completely."), strong: !engine.phones.isEmpty)
            if !engine.phones.isEmpty {
                Label(L("Bluetooth is on nearby: %@. If that is your phone, it may hold on to the glasses.", engine.phones.joined(separator: ", ")), systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.orange).padding(.leading, 40).fixedSize(horizontal: false, vertical: true)
            }
            tip(3, L("Still nothing? Use pairing mode"), L("Fold the arms, hold the capture button until the light blinks blue, then open them."), strong: engine.bondLost || engine.phase == .takingOwner || engine.slow && engine.phones.isEmpty)
            Spacer(minLength: 0)
        }
        .padding(28)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func tip(_ n: Int, _ title: String, _ text: String, strong: Bool) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(n)").font(.headline).foregroundStyle(strong ? Color.white : Color.primary)
                .frame(width: 28, height: 28).background(Circle().fill(strong ? Color.orange : Color.secondary.opacity(0.18)))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private static let date: DateFormatter = { let f = DateFormatter(); f.locale = uiLocale; f.setLocalizedDateFormatFromTemplate("dMMMMHHmm"); return f }()

    private func row(_ clip: Clip) -> some View {
        let file = engine.files[clip.handle]
        thumbs.want(clip, file)
        return HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 7).fill(Color.secondary.opacity(0.15))
                if let i = thumbs.images[clip.handle] { Image(nsImage: i).resizable().scaledToFill() } else { Image(systemName: clip.isVideo ? "video" : "photo").foregroundStyle(.secondary) }
            }
            .frame(width: 44, height: 44).clipShape(RoundedRectangle(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 2) {
                Text(clip.date.map { MainView.date.string(from: $0) } ?? L("No date"))
                Text(sizeText(clip.total)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            badge(engine.states[clip.handle] ?? .onGlasses)
        }
        .padding(.horizontal, 20).padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture { if let file { open(file) } }
    }

    @ViewBuilder private func badge(_ s: ClipState) -> some View {
        switch s {
        case .onGlasses: Text(L("Waiting")).font(.callout).foregroundStyle(.secondary)
        case .copying(let p): HStack(spacing: 8) { ProgressView(value: p).frame(width: 70); Text("\(Int(p * 100))%").font(.callout.monospacedDigit()).foregroundStyle(.secondary) }
        case .copied: Label(L("On the Mac"), systemImage: "checkmark.circle.fill").font(.callout).foregroundStyle(.green)
        case .gone: Label(L("On the Mac, deleted from the glasses"), systemImage: "checkmark.circle.fill").font(.callout).foregroundStyle(.green)
        case .doubtful: Label(L("The copy does not open, kept on the glasses"), systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.orange)
        }
    }

    // MARK: bottom

    private var footer: some View {
        HStack(spacing: 14) {
            Toggle(L("Delete from the glasses after copying"), isOn: $engine.deleteAfter)
                .help(L("Only what is on the Mac complete, and opens, is deleted"))
            Spacer()
            if let b = engine.battery { Label("\(b)%", systemImage: b < 20 ? "battery.25" : "battery.100").font(.callout).foregroundStyle(b < 20 ? Color.orange : Color.secondary) }
            if engine.busy { Button(L("Stop")) { engine.stop() } }
        }
    }

    private func open(_ url: URL) { NSWorkspace.shared.open(url) }
}
