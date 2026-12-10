import CoreAudio
import AudioToolbox
import Foundation
import Combine

struct AudioDevice: Identifiable, Equatable {
    let id: AudioObjectID
    let uid: String
    let name: String
    let transport: UInt32

    /// SF Symbol that matches what Control Center shows for this kind of device.
    func symbol(input: Bool) -> String {
        let lower = name.lowercased()
        if lower.contains("airpods max") { return "airpodsmax" }
        if lower.contains("airpods pro") { return "airpodspro" }
        if lower.contains("airpods") { return "airpods" }
        if lower.contains("beats") { return "beats.headphones" }
        if lower.contains("homepod") { return "homepod.fill" }
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn:
            return input ? "mic.fill" : "laptopcomputer"
        case kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeHDMI:
            return "display"
        case kAudioDeviceTransportTypeAirPlay:
            return "airplayaudio"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return input ? "mic.fill" : "headphones"
        case kAudioDeviceTransportTypeUSB:
            return input ? "mic.fill" : "hifispeaker.fill"
        case kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate:
            return "waveform"
        default:
            return input ? "mic.fill" : "speaker.wave.2.fill"
        }
    }
}

/// Lists input/output devices, tracks the defaults and their volume/mute.
final class DeviceManager: ObservableObject {
    @Published private(set) var outputs: [AudioDevice] = []
    @Published private(set) var inputs: [AudioDevice] = []
    @Published private(set) var defaultOutput: AudioObjectID = .unknownObject
    @Published private(set) var defaultInput: AudioObjectID = .unknownObject

    @Published private(set) var outputVolume: Float = 0
    @Published private(set) var outputMuted = false
    @Published private(set) var outputVolumeSettable = false
    @Published private(set) var inputVolume: Float = 0
    @Published private(set) var inputMuted = false
    @Published private(set) var inputVolumeSettable = false

    /// Fires when taps must be rebuilt: the default output changed, the device
    /// disappeared, or its sample rate changed (Bluetooth A2DP <-> call mode).
    let defaultOutputChanged = PassthroughSubject<AudioObjectID, Never>()

    private var healthListeners: [CAListener] = []

    private var systemListeners: [CAListener] = []
    private var outputListeners: [CAListener] = []
    private var inputListeners: [CAListener] = []

    init() {
        reloadDevices()
        reloadDefaults(notify: false)
        systemListeners = [
            CAListener(.system, caAddress(kAudioHardwarePropertyDevices)) { [weak self] in self?.reloadDevices() },
            CAListener(.system, caAddress(kAudioHardwarePropertyDefaultOutputDevice)) { [weak self] in self?.reloadDefaults(notify: true) },
            CAListener(.system, caAddress(kAudioHardwarePropertyDefaultInputDevice)) { [weak self] in self?.reloadDefaults(notify: false) },
        ]
    }

    // MARK: Devices

    private func reloadDevices() {
        let ids = CA.array(.system, caAddress(kAudioHardwarePropertyDevices), of: AudioObjectID.self, zero: 0)
        var outs: [AudioDevice] = []
        var ins: [AudioDevice] = []
        for id in ids {
            guard let uid = CA.deviceUID(id) else { continue }
            // Skip our own private aggregates and other hidden plumbing.
            if uid.hasPrefix(AppTap.aggregatePrefix) { continue }
            let hidden = CA.get(id, caAddress(kAudioDevicePropertyIsHidden), initial: UInt32(0)) ?? 0
            if hidden != 0 { continue }
            let name = CA.string(id, caAddress(kAudioObjectPropertyName)) ?? "Unknown Device"
            let transport = CA.get(id, caAddress(kAudioDevicePropertyTransportType), initial: UInt32(0)) ?? 0
            if transport == kAudioDeviceTransportTypeAggregate && name.hasPrefix("CADefaultDevice") { continue }
            let dev = AudioDevice(id: id, uid: uid, name: name, transport: transport)
            let canBeDefaultOut = (CA.get(id, caAddress(kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeOutput), initial: UInt32(1)) ?? 1) != 0
            let canBeDefaultIn = (CA.get(id, caAddress(kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeInput), initial: UInt32(1)) ?? 1) != 0
            if CA.channelCount(id, scope: kAudioObjectPropertyScopeOutput) > 0 && canBeDefaultOut { outs.append(dev) }
            if CA.channelCount(id, scope: kAudioObjectPropertyScopeInput) > 0 && canBeDefaultIn { ins.append(dev) }
        }
        // Built-in first, then alphabetical, like Control Center.
        func sort(_ a: AudioDevice, _ b: AudioDevice) -> Bool {
            let ab = a.transport == kAudioDeviceTransportTypeBuiltIn, bb = b.transport == kAudioDeviceTransportTypeBuiltIn
            if ab != bb { return ab }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        outputs = outs.sorted(by: sort)
        inputs = ins.sorted(by: sort)
    }

    private func reloadDefaults(notify: Bool) {
        let newOut = CA.defaultDevice(input: false)
        let newIn = CA.defaultDevice(input: true)
        let outChanged = newOut != defaultOutput
        if outChanged {
            defaultOutput = newOut
            outputListeners = volumeListeners(for: newOut, scope: kAudioObjectPropertyScopeOutput)
            healthListeners = outputHealthListeners(for: newOut)
        }
        if newIn != defaultInput {
            defaultInput = newIn
            inputListeners = volumeListeners(for: newIn, scope: kAudioObjectPropertyScopeInput)
        }
        refreshVolumes()
        if outChanged && notify { defaultOutputChanged.send(newOut) }
    }

    private func volumeListeners(for id: AudioObjectID, scope: AudioObjectPropertyScope) -> [CAListener] {
        guard id.isValid else { return [] }
        let selectors = [kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyMute]
        return selectors.compactMap { sel in
            let addr = caAddress(sel, scope)
            guard CA.has(id, addr) else { return nil }
            return CAListener(id, addr) { [weak self] in self?.refreshVolumes() }
        }
    }

    private func outputHealthListeners(for id: AudioObjectID) -> [CAListener] {
        guard id.isValid else { return [] }
        return [kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyNominalSampleRate].compactMap { sel in
            let addr = caAddress(sel)
            guard CA.has(id, addr) else { return nil }
            return CAListener(id, addr) { [weak self] in
                guard let self, id == self.defaultOutput else { return }
                self.defaultOutputChanged.send(id)
            }
        }
    }

    func refreshVolumes() {
        (outputVolume, outputMuted, outputVolumeSettable) = readVolume(defaultOutput, scope: kAudioObjectPropertyScopeOutput)
        (inputVolume, inputMuted, inputVolumeSettable) = readVolume(defaultInput, scope: kAudioObjectPropertyScopeInput)
    }

    // MARK: Volume

    private func volumeAddress(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> AudioObjectPropertyAddress? {
        let virtual = caAddress(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope)
        if CA.has(id, virtual) { return virtual }
        let scalar = caAddress(kAudioDevicePropertyVolumeScalar, scope)
        if CA.has(id, scalar) { return scalar }
        return nil
    }

    private func readVolume(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> (Float, Bool, Bool) {
        guard id.isValid else { return (0, false, false) }
        var volume: Float = 1
        var settable = false
        if let addr = volumeAddress(id, scope: scope) {
            volume = CA.get(id, addr, initial: Float32(0)) ?? 0
            settable = CA.isSettable(id, addr)
        }
        let mute = (CA.get(id, caAddress(kAudioDevicePropertyMute, scope), initial: UInt32(0)) ?? 0) != 0
        return (volume, mute, settable)
    }

    func setVolume(_ value: Float, input: Bool) {
        let id = input ? defaultInput : defaultOutput
        let scope = input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput
        guard let addr = volumeAddress(id, scope: scope) else { return }
        let clamped = Float32(min(max(value, 0), 1))
        CA.set(id, addr, clamped)
        // Dragging the slider up un-mutes, as in Control Center.
        if clamped > 0, (input ? inputMuted : outputMuted) { setMuted(false, input: input) }
        if input { inputVolume = clamped } else { outputVolume = clamped }
    }

    func setMuted(_ muted: Bool, input: Bool) {
        let id = input ? defaultInput : defaultOutput
        let scope = input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput
        let addr = caAddress(kAudioDevicePropertyMute, scope)
        if CA.isSettable(id, addr) {
            CA.set(id, addr, UInt32(muted ? 1 : 0))
        }
        if input { inputMuted = muted } else { outputMuted = muted }
    }

    func select(_ device: AudioDevice, input: Bool) {
        CA.setDefaultDevice(device.id, input: input)
    }
}
