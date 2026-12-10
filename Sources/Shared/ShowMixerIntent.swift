import AppIntents
import Foundation
import AppKit

extension Notification.Name {
    static let showSoundMixer = Notification.Name("com.local.SoundMixer.show")
}

enum SoundMixerLinks {
    static let show = URL(string: "soundmixer://show")!
}

/// Compiled into BOTH the app and the Control Center extension.
/// With `openAppWhenRun`, the system launches/activates Sound Mixer and runs
/// `perform()` in the app process, which shows the panel. If a system ever runs
/// it in the extension instead, we fall back to opening the app's URL scheme.
struct ShowMixerIntent: AppIntent {
    static var title: LocalizedStringResource = "Show Sound Mixer"
    static var description = IntentDescription("Opens the Sound Mixer panel with per-app volume controls.")
    static var openAppWhenRun: Bool = true
    static var isDiscoverable: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        #if SOUNDMIXER_APP
        NotificationCenter.default.post(name: .showSoundMixer, object: nil)
        #else
        NSWorkspace.shared.open(SoundMixerLinks.show)
        #endif
        return .result()
    }
}
