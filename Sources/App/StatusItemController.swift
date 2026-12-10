import AppKit
import Combine

/// The menu bar icon. Its symbol follows the output volume like Apple's Sound item.
@MainActor
final class StatusItemController: NSObject {
    private let item: NSStatusItem
    private let onClick: () -> Void
    private var bag = Set<AnyCancellable>()

    init(devices: DeviceManager, onClick: @escaping () -> Void) {
        self.item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.onClick = onClick
        super.init()
        item.autosaveName = "SoundMixerStatusItem"
        if let button = item.button {
            button.target = self
            button.action = #selector(clicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        devices.$outputVolume.combineLatest(devices.$outputMuted)
            .receive(on: RunLoop.main)
            .sink { [weak self] volume, muted in
                MainActor.assumeIsolated { self?.updateIcon(volume: volume, muted: muted) }
            }
            .store(in: &bag)
    }

    deinit {
        let item = self.item
        DispatchQueue.main.async { NSStatusBar.system.removeStatusItem(item) }
    }

    /// The icon's frame in screen coordinates, used to anchor the panel.
    var buttonFrameOnScreen: NSRect? {
        guard let button = item.button, let window = button.window else { return nil }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }

    @objc private func clicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            showMenu()
        } else {
            onClick()
        }
    }

    // MARK: Right-click menu (glass level)

    private func showMenu() {
        let glass = GlassSettings.shared
        let menu = NSMenu()

        let header = NSMenuItem(title: "Glass", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let follow = NSMenuItem(title: "Match System Setting", action: #selector(followSystem), keyEquivalent: "")
        follow.target = self
        follow.state = glass.followSystem ? .on : .off
        if glass.systemLevel == nil {
            follow.toolTip = "Couldn't read the Liquid Glass setting; using Clear."
        }
        menu.addItem(follow)

        for (index, preset) in GlassSettings.presets.enumerated() {
            let entry = NSMenuItem(title: preset.0, action: #selector(pickPreset(_:)), keyEquivalent: "")
            entry.target = self
            entry.tag = index
            entry.indentationLevel = 1
            entry.state = (!glass.followSystem && abs(glass.manualLevel - preset.1) < 0.01) ? .on : .off
            menu.addItem(entry)
        }

        menu.addItem(.separator())
        let backdropHeader = NSMenuItem(title: "Backdrop", action: nil, keyEquivalent: "")
        backdropHeader.isEnabled = false
        menu.addItem(backdropHeader)
        for (index, style) in GlassSettings.Backdrop.allCases.enumerated() {
            let entry = NSMenuItem(title: style.title, action: #selector(pickBackdrop(_:)), keyEquivalent: "")
            entry.target = self
            entry.tag = index
            entry.indentationLevel = 1
            entry.state = glass.backdrop == style ? .on : .off
            menu.addItem(entry)
        }

        let strength = NSMenuItem()
        strength.view = backdropSliderView(value: glass.backdropStrength, enabled: glass.backdrop == .controlCenter)
        menu.addItem(strength)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Sound Mixer", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)

        item.menu = menu
        item.button?.performClick(nil)
        item.menu = nil
    }

    @objc private func followSystem() {
        GlassSettings.shared.followSystem = true
        GlassSettings.shared.refresh()
    }

    /// "Clearer ⟷ Blurrier" slider shown inside the menu; updates the open panel live.
    private func backdropSliderView(value: Double, enabled: Bool) -> NSView {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 30))
        let left = NSTextField(labelWithString: "Clearer")
        let right = NSTextField(labelWithString: "Blurrier")
        for label in [left, right] {
            label.font = .systemFont(ofSize: 11)
            label.textColor = .secondaryLabelColor
        }
        let slider = NSSlider(value: value, minValue: 0, maxValue: 1, target: self, action: #selector(backdropSliderChanged(_:)))
        slider.isContinuous = true
        slider.controlSize = .small
        slider.isEnabled = enabled
        let stack = NSStackView(views: [left, slider, right])
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 28, bottom: 0, right: 14)
        stack.frame = container.bounds
        stack.autoresizingMask = [.width, .height]
        container.addSubview(stack)
        return container
    }

    @objc private func backdropSliderChanged(_ sender: NSSlider) {
        GlassSettings.shared.backdropStrength = sender.doubleValue
    }

    @objc private func pickBackdrop(_ sender: NSMenuItem) {
        GlassSettings.shared.backdrop = GlassSettings.Backdrop.allCases[sender.tag]
    }

    @objc private func pickPreset(_ sender: NSMenuItem) {
        let glass = GlassSettings.shared
        glass.manualLevel = GlassSettings.presets[sender.tag].1
        glass.followSystem = false
    }

    private func updateIcon(volume: Float, muted: Bool) {
        let name: String
        if muted || volume <= 0.001 { name = "speaker.slash.fill" }
        else if volume < 0.34 { name = "speaker.wave.1.fill" }
        else if volume < 0.67 { name = "speaker.wave.2.fill" }
        else { name = "speaker.wave.3.fill" }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "Sound Mixer")
        image?.isTemplate = true
        item.button?.image = image
        item.button?.toolTip = "Sound Mixer – \(Int((volume * 100).rounded()))%"
    }
}
