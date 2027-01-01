import AppKit
import SwiftUI

/// A card in the top right corner, over any window, that goes away by itself. macOS refuses its own notifications to
/// this locally built app; a card needs no permission.
@MainActor
final class Banner {
    private var panel: NSPanel?
    private var closing: Task<Void, Never>?
    var onClick: () -> Void = {}

    func show(_ title: String, _ text: String, sticky: Bool) {
        hide()
        let view = NSHostingView(rootView: Card(title: title, text: text, warning: sticky) { [weak self] in self?.hide(); self?.onClick() })
        let size = view.fittingSize
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.contentView = view
        if let area = NSScreen.main?.visibleFrame { p.setFrameOrigin(NSPoint(x: area.maxX - size.width - 14, y: area.maxY - size.height - 12)) }
        p.orderFrontRegardless()
        panel = p
        closing = Task { [weak self] in
            try? await Task.sleep(nanoseconds: (sticky ? 60 : 8) * 1_000_000_000)
            if !Task.isCancelled { self?.hide() }
        }
    }

    func hide() {
        closing?.cancel()
        panel?.orderOut(nil)
        panel = nil
    }
}

private struct Card: View {
    let title: String
    let text: String
    let warning: Bool
    let click: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: warning ? "exclamationmark.triangle.fill" : "eyeglasses").font(.title2).foregroundStyle(warning ? Color.orange : Color.accentColor).frame(width: 30)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(width: 340)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color(nsColor: .windowBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.secondary.opacity(0.25)))
        .contentShape(Rectangle())
        .onTapGesture(perform: click)
    }
}
