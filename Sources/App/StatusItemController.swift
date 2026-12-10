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

    @objc private func clicked() { onClick() }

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
