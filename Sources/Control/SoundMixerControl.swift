import AppIntents
import SwiftUI
import WidgetKit

/// The Control Center tile. Add it via Control Center › Edit Controls › Sound Mixer.
struct SoundMixerControl: ControlWidget {
    static let kind = "com.local.SoundMixer.Control.show"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: ShowMixerIntent()) {
                Label("Sound Mixer", systemImage: "slider.vertical.3")
            }
        }
        .displayName("Sound Mixer")
        .description("Per-app volume, output and input devices.")
    }
}

@main
struct SoundMixerControlBundle: WidgetBundle {
    var body: some Widget {
        SoundMixerControl()
    }
}
