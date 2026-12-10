import SwiftUI
import AppKit

// "C · App tiles" — Control Center–style mixer built from real Liquid Glass.
//
// Like Control Center on macOS 26/27 there is no container panel: every module
// is its own glass platter floating over the desktop. All platters live in one
// GlassEffectContainer, so they refract together and morph (glassEffectID) when
// apps appear/disappear or the device list opens.

enum CCMetrics {
    static let width: CGFloat = 300
    static let gap: CGFloat = 12
    static let soundRadius: CGFloat = 26
    static let tileRadius: CGFloat = 22
    static let pad: CGFloat = 16
    static let smallCircle: CGFloat = 26
    static var roundButton: CGFloat { (width - gap * 3) / 4 }   // 4 across, like CC's circle row
}

private let ccSpring = Animation.spring(response: 0.34, dampingFraction: 0.84)

struct MixerPanel: View {
    @EnvironmentObject var model: MixerModel

    var body: some View {
        PanelStack(devices: model.devices)
            .frame(width: CCMetrics.width)
            .font(.system(size: 13))
    }
}

private struct PanelStack: View {
    @EnvironmentObject var model: MixerModel
    @ObservedObject var devices: DeviceManager
    @State private var showDevices = false
    @Namespace private var glass

    var body: some View {
        GlassEffectContainer(spacing: CCMetrics.gap) {
            VStack(spacing: CCMetrics.gap) {
                if let error = model.tapError {
                    PermissionModule(message: error) { model.openPrivacySettings() }
                        .glassEffectID("permission", in: glass)
                }

                SoundModule(devices: devices, showDevices: $showDevices)
                    .glassEffectID("sound", in: glass)

                if showDevices {
                    DevicesModule(devices: devices)
                        .glassEffectID("devices", in: glass)
                        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
                }

                if model.sessions.isEmpty {
                    Text("No apps are playing sound")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .glassPlatter(CCMetrics.tileRadius)
                        .glassEffectID("empty", in: glass)
                } else {
                    ForEach(model.sessions) { session in
                        AppTile(session: session)
                            .glassEffectID(session.id, in: glass)
                            .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    }
                }

                HStack(spacing: CCMetrics.gap) {
                    RoundGlassButton(symbol: "airplayaudio", isOn: showDevices,
                                     help: showDevices ? "Hide devices" : "Output & input devices") {
                        showDevices.toggle()
                    }
                    RoundGlassButton(symbol: devices.inputMuted ? "mic.slash.fill" : "mic.fill",
                                     isOn: devices.inputMuted,
                                     help: devices.inputMuted ? "Unmute microphone" : "Mute microphone") {
                        devices.setMuted(!devices.inputMuted, input: true)
                    }
                    RoundGlassButton(symbol: model.allMuted ? "speaker.slash.fill" : "speaker.slash",
                                     isOn: model.allMuted,
                                     help: model.allMuted ? "Unmute all apps" : "Mute all apps") {
                        model.toggleMuteAll()
                    }
                    .disabled(model.sessions.isEmpty)
                    RoundGlassButton(symbol: "power", isOn: false, help: "Quit Sound Mixer") {
                        NSApp.terminate(nil)
                    }
                }

                HStack(spacing: 8) {
                    PillButton(title: "Sound Settings…") {
                        NotificationCenter.default.post(name: Notification.Name("SoundMixer.closePanel"), object: nil)
                        model.openSoundSettings()
                    }
                    PillButton(title: "Open at Login",
                               symbol: model.launchAtLogin ? "checkmark" : nil) {
                        model.setLaunchAtLogin(!model.launchAtLogin)
                    }
                }
            }
        }
        .animation(ccSpring, value: showDevices)
        .animation(ccSpring, value: model.sessions.map(\.id))
        .animation(ccSpring, value: model.tapError)
    }
}

// MARK: - Modules

/// Applies Liquid Glass at the level from GlassSettings (follows the system
/// Liquid Glass setting when it can be read).
private struct CCGlass<S: Shape>: ViewModifier {
    let shape: S
    var interactive = false
    @ObservedObject private var settings = GlassSettings.shared
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content.glassEffect(settings.glass(dark: scheme == .dark, interactive: interactive), in: shape)
    }
}

private extension View {
    func ccGlass<S: Shape>(_ shape: S, interactive: Bool = false) -> some View {
        modifier(CCGlass(shape: shape, interactive: interactive))
    }

    func glassPlatter(_ radius: CGFloat) -> some View {
        ccGlass(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

/// Control Center's "Sound" module: title, device glyph + slider + white AirPlay circle.
private struct SoundModule: View {
    @ObservedObject var devices: DeviceManager
    @Binding var showDevices: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Sound").font(.system(size: 13, weight: .semibold))
            HStack(spacing: 10) {
                Button { devices.setMuted(!devices.outputMuted, input: false) } label: {
                    Image(systemName: glyph)
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 18, height: 18)
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.plain)
                .foregroundStyle(devices.outputMuted ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary))
                .help(devices.outputMuted ? "Unmute" : "Mute")
                .accessibilityLabel(devices.outputMuted ? "Unmute output" : "Mute output")

                CCSlider(value: devices.outputMuted ? 0 : devices.outputVolume,
                         enabled: devices.outputVolumeSettable) { devices.setVolume($0, input: false) }
                    .accessibilityLabel("Output volume")

                Button { showDevices.toggle() } label: {
                    Image(systemName: "airplayaudio")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(showDevices ? Color.white : Color.accentColor)
                        .frame(width: CCMetrics.smallCircle, height: CCMetrics.smallCircle)
                        .background(Circle().fill(showDevices ? Color.accentColor : Color.white))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(showDevices ? "Hide devices" : "Show devices")
                .accessibilityLabel(showDevices ? "Hide output devices" : "Show output devices")
            }
        }
        .padding(.horizontal, CCMetrics.pad)
        .padding(.top, 13)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassPlatter(CCMetrics.soundRadius)
    }

    /// Control Center shows the output's own glyph (AirPods, speaker…).
    private var glyph: String {
        if devices.outputMuted || devices.outputVolume < 0.005 { return "speaker.slash.fill" }
        if let dev = devices.outputs.first(where: { $0.id == devices.defaultOutput }) {
            let s = dev.symbol(input: false)
            if s != "laptopcomputer" && s != "speaker.wave.2.fill" { return s }
        }
        if devices.outputVolume < 0.34 { return "speaker.wave.1.fill" }
        if devices.outputVolume < 0.67 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }
}

/// Opens from the AirPlay circle: outputs, then the microphone level and inputs.
private struct DevicesModule: View {
    @ObservedObject var devices: DeviceManager

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionLabel("Output")
            ForEach(devices.outputs) { dev in
                DeviceRow(device: dev, input: false, selected: dev.id == devices.defaultOutput) {
                    devices.select(dev, input: false)
                }
            }

            SectionLabel("Microphone").padding(.top, 8)
            HStack(spacing: 10) {
                Button { devices.setMuted(!devices.inputMuted, input: true) } label: {
                    Image(systemName: devices.inputMuted ? "mic.slash.fill" : "mic.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 18, height: 18)
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.plain)
                .foregroundStyle(devices.inputMuted ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary))
                .accessibilityLabel(devices.inputMuted ? "Unmute microphone" : "Mute microphone")
                CCSlider(value: devices.inputMuted ? 0 : devices.inputVolume,
                         enabled: devices.inputVolumeSettable) { devices.setVolume($0, input: true) }
                    .accessibilityLabel("Microphone volume")
            }
            .padding(.bottom, 2)
            ForEach(devices.inputs) { dev in
                DeviceRow(device: dev, input: true, selected: dev.id == devices.defaultInput) {
                    devices.select(dev, input: true)
                }
            }
        }
        .padding(.horizontal, CCMetrics.pad)
        .padding(.vertical, 13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassPlatter(CCMetrics.soundRadius)
    }
}

private struct SectionLabel: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.bottom, 2)
    }
}

private struct DeviceRow: View {
    let device: AudioDevice
    let input: Bool
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: device.symbol(input: input))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(selected ? Color.white : Color.primary)
                    .frame(width: CCMetrics.smallCircle, height: CCMetrics.smallCircle)
                    .background(Circle().fill(selected ? Color.accentColor : Color.primary.opacity(0.12)))
                Text(device.name)
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(hovering ? 0.08 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, -6)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// One app = one glass tile, styled like Control Center's Display module.
private struct AppTile: View {
    @EnvironmentObject var model: MixerModel
    let session: AppSession
    @State private var hovering = false

    private var percentText: String {
        if !session.isControllable { return "System" }
        return session.muted ? "Muted" : "\(Int((session.volume * 100).rounded()))%"
    }

    private var glyph: String {
        if session.muted || session.volume < 0.005 { return "speaker.slash.fill" }
        if session.volume < 0.34 { return "speaker.wave.1.fill" }
        if session.volume < 0.67 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(nsImage: session.icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 20, height: 20)
                    .saturation(session.muted ? 0 : 1)
                    .opacity(session.muted ? 0.5 : 1)
                Text(session.name)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .foregroundStyle(session.isPlaying ? .primary : .secondary)
                Spacer(minLength: 4)
                if session.isPinned || hovering {
                    Button { model.togglePin(session.id) } label: {
                        Image(systemName: session.isPinned ? "pin.fill" : "pin")
                            .font(.system(size: 10, weight: .semibold))
                            .rotationEffect(.degrees(45))
                            .frame(width: 16, height: 16)
                            .contentShape(Rectangle())
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(session.isPinned ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary))
                    .help(session.isPinned ? "Unpin \(session.name)" : "Pin \(session.name) to always show it")
                    .accessibilityLabel(session.isPinned ? "Unpin \(session.name)" : "Pin \(session.name)")
                    .transition(.opacity)
                }
                Text(percentText)
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
            }
            HStack(spacing: 10) {
                Button { model.toggleMute(session.id) } label: {
                    Image(systemName: glyph)
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 18, height: 18)
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.plain)
                .foregroundStyle(session.muted ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary))
                .disabled(!session.isControllable)
                .help(session.muted ? "Unmute \(session.name)" : "Mute \(session.name)")
                .accessibilityLabel(session.muted ? "Unmute \(session.name)" : "Mute \(session.name)")

                CCSlider(value: session.volume, dimmed: session.muted, enabled: session.isControllable,
                         height: 18) { model.setVolume($0, for: session.id) }
                    .accessibilityLabel("\(session.name) volume")
            }
        }
        .padding(.horizontal, CCMetrics.pad)
        .padding(.top, 12)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassPlatter(CCMetrics.tileRadius)
        .onHover { h in withAnimation(.easeOut(duration: 0.15)) { hovering = h } }
        .contextMenu {
            Button(session.isPinned ? "Unpin" : "Pin to Mixer") { model.togglePin(session.id) }
            Button(session.muted ? "Unmute" : "Mute") { model.toggleMute(session.id) }
            Button("Reset to 100%") { model.setVolume(1, for: session.id) }
        }
    }
}

// MARK: - Controls

/// Control Center's slider: no knob, a thin capsule with a solid fill that
/// thickens on hover and while dragging. Click or drag anywhere on it.
struct CCSlider: View {
    let value: Float
    var dimmed = false
    var enabled = true
    var height: CGFloat = 22
    let onChange: (Float) -> Void

    @State private var dragging = false
    @State private var hovering = false

    var body: some View {
        GeometryReader { geo in
            let w = max(geo.size.width, 1)
            let thickness: CGFloat = dragging ? 9 : (hovering && enabled ? 7 : 5)
            let v = CGFloat(min(max(value, 0), 1))
            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(0.17))
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(dimmed || !enabled ? 0.4 : 0.95))
                    .frame(width: v <= 0 ? 0 : max(thickness, w * v))
            }
            .frame(height: thickness)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        guard enabled else { return }
                        if !dragging { withAnimation(.spring(response: 0.22, dampingFraction: 0.8)) { dragging = true } }
                        onChange(Float(min(max(g.location.x / w, 0), 1)))
                    }
                    .onEnded { _ in
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { dragging = false }
                    }
            )
            .onHover { h in withAnimation(.easeOut(duration: 0.15)) { hovering = h } }
        }
        .frame(height: height)
        .accessibilityElement()
        .accessibilityValue("\(Int((value * 100).rounded())) percent")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: onChange(min(value + 0.0625, 1))
            case .decrement: onChange(max(value - 0.0625, 0))
            @unknown default: break
            }
        }
    }
}

/// Round interactive glass button. "On" looks like Control Center's lit
/// toggles: a solid white disc with an accent-colored glyph.
private struct RoundGlassButton: View {
    let symbol: String
    let isOn: Bool
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(isOn ? Color.accentColor : Color.primary)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: CCMetrics.roundButton, height: CCMetrics.roundButton)
                .background(Circle().fill(Color.white).opacity(isOn ? 1 : 0))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .ccGlass(Circle(), interactive: true)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// The small "Edit Controls"–style capsule at the bottom of Control Center.
private struct PillButton: View {
    let title: String
    var symbol: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let symbol {
                    Image(systemName: symbol).font(.system(size: 10, weight: .bold))
                }
                Text(title).font(.system(size: 12, weight: .medium))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .ccGlass(Capsule(), interactive: true)
    }
}

private struct PermissionModule: View {
    let message: String
    let open: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.orange)
                    .frame(width: CCMetrics.smallCircle, height: CCMetrics.smallCircle)
                    .background(Circle().fill(Color.primary.opacity(0.12)))
                Text(message)
                    .font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                PillButton(title: "Open Privacy Settings…", action: open)
            }
        }
        .padding(CCMetrics.pad)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassPlatter(CCMetrics.tileRadius)
    }
}
