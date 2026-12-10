import AppKit
import Combine
import os

private let log = Logger(subsystem: "com.local.SoundMixer", category: "app")

/// AppKit lifecycle (not SwiftUI's) so URL opens, reopen events and the
/// Control Center intent can all reach the same floating panel.
@main
@MainActor
enum SoundMixerMain {
    private static var delegate: AppDelegate?

    static func main() {
        let app = NSApplication.shared
        let d = AppDelegate()
        delegate = d
        app.delegate = d
        app.setActivationPolicy(.accessory)   // also LSUIElement in Info.plist
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var model: MixerModel!
    private var panel: PanelController!
    private var statusItem: StatusItemController?
    private var bag = Set<AnyCancellable>()

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Fallback path for soundmixer:// links on any lifecycle quirk.
        NSAppleEventManager.shared().setEventHandler(self,
            andSelector: #selector(handleGetURL(_:withReply:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        model = MixerModel()
        panel = PanelController(model: model)

        model.$showMenuBarIcon
            .removeDuplicates()
            .sink { [weak self] show in
                MainActor.assumeIsolated { self?.setStatusItemVisible(show) }
            }
            .store(in: &bag)

        NotificationCenter.default.addObserver(forName: .showSoundMixer, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.showPanel() }
        }
    }

    private func setStatusItemVisible(_ show: Bool) {
        if show, statusItem == nil {
            statusItem = StatusItemController(devices: model.devices) { [weak self] in
                self?.panel.toggle(anchor: self?.statusItem?.buttonFrameOnScreen)
            }
        } else if !show {
            statusItem = nil
        }
    }

    private func showPanel() {
        panel.show(anchor: statusItem?.buttonFrameOnScreen)
    }

    // soundmixer://show (from the Control Center tile or anywhere else).
    func application(_ application: NSApplication, open urls: [URL]) {
        if urls.contains(where: { $0.scheme == "soundmixer" }) { showPanel() }
    }

    @objc private func handleGetURL(_ event: NSAppleEventDescriptor, withReply reply: NSAppleEventDescriptor) {
        guard let s = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let url = URL(string: s), url.scheme == "soundmixer" else { return }
        log.info("url: \(s, privacy: .public)")
        showPanel()
    }

    /// Double-clicking the app (e.g. when the menu bar icon is hidden) opens the panel.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel()
        return false
    }
}
