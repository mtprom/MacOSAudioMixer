import AppKit
import SwiftUI

extension Notification.Name {
    static let closeSoundMixer = Notification.Name("SoundMixer.closePanel")
}

/// Borderless, non-activating floating panel that hosts the SwiftUI mixer.
/// The window itself is fully transparent; the SwiftUI root draws the glass
/// background and rounded shape, so it looks like a Control Center module.
final class FloatingPanel: NSPanel {
    var onDismiss: (() -> Void)?

    init(initialSize: NSSize) {
        super.init(contentRect: NSRect(origin: .zero, size: initialSize),
                   styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                   backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .popUpMenu
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false   // the glass modules draw their own depth
        hidesOnDeactivate = false
        isMovable = false
        isReleasedWhenClosed = false
        animationBehavior = .utilityWindow
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    // Liquid Glass draws a pale "inactive" look unless its window has the active
    // appearance. These private AppKit hooks (used by Xcode's own bezel panels and
    // apps like volumeHUD, agua and Lunar) keep the full glass without stealing
    // focus from the app you're using.
    @objc(_hasActiveAppearanceIgnoringKeyFocus) func _hasActiveAppearanceIgnoringKeyFocus() -> Bool { true }
    @objc(_hasActiveAppearance) func _hasActiveAppearance() -> Bool { true }
    @objc(_hasKeyAppearance) func _hasKeyAppearance() -> Bool { true }

    /// Esc
    override func cancelOperation(_ sender: Any?) { onDismiss?() }

    override func resignKey() {
        super.resignKey()
        onDismiss?()
    }
}

/// Control Center blurs and dims the whole area behind its modules (the gaps
/// too), and the glass modules sit on top of that. This is that backdrop.
/// `state = .active` keeps it vivid even though we're a non-activating panel.
private struct CCBackdrop: NSViewRepresentable {
    var radius: CGFloat
    var material: NSVisualEffectView.Material

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.blendingMode = .behindWindow
        v.state = .active
        v.maskImage = Self.mask(radius: radius)
        v.material = material
        return v
    }

    func updateNSView(_ v: NSVisualEffectView, context: Context) {
        v.material = material
    }

    static func mask(radius: CGFloat) -> NSImage {
        let edge = radius * 2 + 1
        let image = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }
}

/// Wraps the mixer view and reports its size so the panel can grow/shrink
/// while keeping its top edge pinned under the menu bar.
private struct PanelRoot: View {
    let model: MixerModel
    let onSize: (CGSize) -> Void
    @Environment(\.colorScheme) private var scheme
    @ObservedObject private var glass = GlassSettings.shared

    var body: some View {
        MixerPanel()
            .environmentObject(model)
            .environmentObject(model.devices)
            .environment(\.appearsActive, true)
            .padding(14)
            .background {
                if glass.backdrop == .controlCenter {
                    BackdropBlur(radius: 34, blur: glass.ccBlurRadius, saturation: glass.ccSaturation)
                        .overlay(Color.black.opacity(glass.ccDim)
                            .clipShape(RoundedRectangle(cornerRadius: 34, style: .continuous)))
                } else if let material = glass.backdrop.material {
                    CCBackdrop(radius: 34, material: material)
                        .overlay(Color.black.opacity(glass.backdropDim)
                            .clipShape(RoundedRectangle(cornerRadius: 34, style: .continuous)))
                }
            }
            .fixedSize(horizontal: true, vertical: true)
            .onGeometryChange(for: CGSize.self, of: { $0.size }) { size in onSize(size) }
            // If the window is ever shorter than the content, keep the top visible.
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

@MainActor
final class PanelController {
    private let model: MixerModel
    private let panel = FloatingPanel(initialSize: NSSize(width: 328, height: 640))
    private var hosting: NSHostingView<AnyView>!
    private var anchor: NSRect?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var lastHide = Date.distantPast
    /// Latest ideal size reported by SwiftUI, recorded even while hidden.
    private var contentSize = NSSize(width: 328, height: 640)

    init(model: MixerModel) {
        self.model = model
        let root = PanelRoot(model: model) { [weak self] size in
            MainActor.assumeIsolated { self?.contentSizeChanged(size) }
        }
        hosting = NSHostingView(rootView: AnyView(root))
        hosting.sizingOptions = []
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = .clear
        panel.contentView = hosting
        panel.onDismiss = { [weak self] in
            MainActor.assumeIsolated { self?.hide() }
        }
        NotificationCenter.default.addObserver(forName: .closeSoundMixer, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.closePanel() }
        }
    }

    /// Called by the panel (e.g. before opening Sound Settings) via the
    /// "SoundMixer.closePanel" notification.
    func closePanel() { hide() }

    var isVisible: Bool { panel.isVisible }

    func toggle(anchor: NSRect?) {
        // A click on the status item first resigns the panel (hiding it); don't reopen immediately.
        if isVisible { hide(); return }
        if Date().timeIntervalSince(lastHide) < 0.25 { return }
        show(anchor: anchor)
    }

    func show(anchor: NSRect?) {
        self.anchor = anchor
        model.refresh()
        model.devices.refreshVolumes()
        GlassSettings.shared.refresh()
        hosting.layoutSubtreeIfNeeded()
        position(size: contentSize)
        panel.alphaValue = 1
        panel.makeKeyAndOrderFront(nil)
        installMonitors()
    }

    func hide() {
        guard panel.isVisible else { return }
        panel.orderOut(nil)
        lastHide = Date()
        removeMonitors()
    }

    private func contentSizeChanged(_ size: CGSize) {
        guard size.width > 10, size.height > 10 else { return }
        contentSize = NSSize(width: ceil(size.width), height: ceil(size.height))
        guard panel.isVisible else { return }
        position(size: contentSize)
    }

    /// Under the status item if we have one, else top-right of the menu bar screen,
    /// where Control Center modules appear.
    private func position(size: NSSize) {
        let screen = anchor.flatMap { a in NSScreen.screens.first { $0.frame.contains(NSPoint(x: a.midX, y: a.midY)) } }
            ?? NSScreen.screens.first ?? NSScreen.main
        guard let screen else { return }
        let visible = screen.visibleFrame
        let margin: CGFloat = 8
        var x: CGFloat
        if let a = anchor {
            x = a.midX - size.width / 2
        } else {
            x = visible.maxX - size.width - margin
        }
        x = min(max(x, visible.minX + margin), visible.maxX - size.width - margin)
        let top = visible.maxY - 6
        let height = min(size.height, visible.height - 12)
        panel.setFrame(NSRect(x: x, y: top - height, width: size.width, height: height), display: true)
        panel.invalidateShadow()
    }

    private func installMonitors() {
        removeMonitors()
        // Clicks in other apps close the panel.
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.hide() }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            if event.keyCode == 53 {   // Esc
                MainActor.assumeIsolated { self?.hide() }
                return nil
            }
            return event
        }
    }

    private func removeMonitors() {
        if let m = globalMonitor { NSEvent.removeMonitor(m) }
        if let m = localMonitor { NSEvent.removeMonitor(m) }
        globalMonitor = nil
        localMonitor = nil
    }
}
