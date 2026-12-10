import CoreAudio
import AudioToolbox
import Foundation
import os

private let log = Logger(subsystem: "com.local.SoundMixer", category: "tap")

/// State shared between the main thread and the real-time IO thread.
/// Aligned 32-bit loads and stores are atomic on arm64, and the IO thread
/// never allocates, locks or calls into Objective-C.
final class GainBox: @unchecked Sendable {
    /// Written by the main thread.
    var target: Float = 1
    /// Written by the IO thread only.
    var current: Float = 1
    var peak: Float = 0
    var everNonZero = false
}

/// One app's audio, captured with a Core Audio process tap (which mutes the
/// app's normal output while we read it), then re-played on the current output
/// device with our gain applied. One tap + one private aggregate per app.
final class AppTap {
    static let aggregatePrefix = "com.local.SoundMixer.agg."

    let processObjects: [AudioObjectID]
    let outputID: AudioObjectID
    let outputUID: String
    let gain = GainBox()
    private(set) var startedAt = Date()

    private var tapID: AudioObjectID = .unknownObject
    private var aggregateID: AudioObjectID = .unknownObject
    private var ioProcID: AudioDeviceIOProcID?
    private(set) var isRunning = false

    init(processObjects: [AudioObjectID], outputID: AudioObjectID, outputUID: String, initialGain: Float) {
        self.processObjects = processObjects
        self.outputID = outputID
        self.outputUID = outputUID
        gain.target = initialGain
        gain.current = initialGain
    }

    deinit { stop() }

    enum TapError: Error, CustomStringConvertible {
        case status(String, OSStatus)
        var description: String {
            switch self { case let .status(what, s): return "\(what) failed (\(s))" }
        }
    }

    struct RenderConfig {
        let tapChannels: Int
        let outL: Int
        let outR: Int
        let mono: Bool
        let coeff: Float
    }

    /// Destroys aggregates left behind by a previous crash of this app.
    static func destroyOrphans() {
        let ids = CA.array(.system, caAddress(kAudioHardwarePropertyDevices), of: AudioObjectID.self, zero: 0)
        for id in ids {
            if let uid = CA.deviceUID(id), uid.hasPrefix(aggregatePrefix) {
                let err = AudioHardwareDestroyAggregateDevice(id)
                log.info("destroyed orphaned aggregate \(uid, privacy: .public) (\(err))")
            }
        }
    }

    func start() throws {
        guard !isRunning else { return }

        // 1. Tap the app's processes; they go silent only while we read the tap.
        let desc = CATapDescription(stereoMixdownOfProcesses: processObjects)
        desc.uuid = UUID()
        desc.name = "SoundMixer tap"
        desc.isPrivate = true
        desc.muteBehavior = .mutedWhenTapped
        var newTap = AudioObjectID.unknownObject
        var err = AudioHardwareCreateProcessTap(desc, &newTap)
        guard err == noErr, newTap.isValid else { throw TapError.status("AudioHardwareCreateProcessTap", err) }
        tapID = newTap
        let tapUID = CA.string(newTap, caAddress(kAudioTapPropertyUID)) ?? desc.uuid.uuidString

        // Drift compensation on Bluetooth outputs causes periodic crackles.
        let transport = CA.get(outputID, caAddress(kAudioDevicePropertyTransportType), initial: UInt32(0)) ?? 0
        let isBluetooth = transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE

        // 2. Private aggregate = real output device + the tap as an input stream.
        let aggUID = AppTap.aggregatePrefix + UUID().uuidString
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "SoundMixer",
            kAudioAggregateDeviceUIDKey: aggUID,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceClockDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: outputUID],
            ],
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapDriftCompensationKey: !isBluetooth,
                 kAudioSubTapUIDKey: tapUID],
            ],
        ]
        var newAgg = AudioObjectID.unknownObject
        err = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &newAgg)
        guard err == noErr, newAgg.isValid else {
            stop()
            throw TapError.status("AudioHardwareCreateAggregateDevice", err)
        }
        aggregateID = newAgg
        waitUntilAlive(newAgg)

        // 3. Channel routing and smoothing.
        let asbd = CA.get(newTap, caAddress(kAudioTapPropertyFormat), initial: AudioStreamBasicDescription())
        let tapChannels = max(1, Int(asbd?.mChannelsPerFrame ?? 2))
        let totalOut = CA.channelCount(outputID, scope: kAudioObjectPropertyScopeOutput)
        var outL = 0
        var outR = min(1, max(0, totalOut - 1))
        let pref = CA.array(outputID, caAddress(kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeOutput),
                            of: UInt32.self, zero: 0)
        if pref.count == 2, pref[0] >= 1, pref[1] >= 1, Int(pref[0]) <= totalOut, Int(pref[1]) <= totalOut {
            outL = Int(pref[0]) - 1
            outR = Int(pref[1]) - 1
        }
        var sampleRate = CA.get(newAgg, caAddress(kAudioDevicePropertyNominalSampleRate), initial: Float64(0)) ?? 0
        if sampleRate <= 0 { sampleRate = 48_000 }
        let coeff = Float(1 - exp(-1 / (sampleRate * 0.03)))   // ~30 ms one-pole smoothing
        let cfg = RenderConfig(tapChannels: tapChannels, outL: outL, outR: outR, mono: totalOut <= 1, coeff: coeff)
        let box = gain

        // 4. IO proc: tap -> device output with gain. nil queue = runs on the HAL's real-time thread.
        var procID: AudioDeviceIOProcID?
        err = AudioDeviceCreateIOProcIDWithBlock(&procID, newAgg, nil) { _, inInput, _, outOutput, _ in
            AppTap.render(input: inInput, output: outOutput, cfg: cfg, gain: box)
        }
        guard err == noErr, let procID else {
            stop()
            throw TapError.status("AudioDeviceCreateIOProcIDWithBlock", err)
        }
        ioProcID = procID

        // Only use the tap stream: leaving the output device's own inputs on
        // lights the mic indicator and drops Bluetooth headsets into call quality.
        let hwInputs = CA.array(outputID, caAddress(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput),
                                of: AudioObjectID.self, zero: 0).count
        if hwInputs > 0 { disableHardwareInputs(aggregate: newAgg, procID: procID, hardwareStreams: hwInputs) }

        err = AudioDeviceStart(newAgg, procID)
        guard err == noErr else {
            stop()
            throw TapError.status("AudioDeviceStart", err)
        }
        startedAt = Date()
        isRunning = true
        log.info("tap started: \(self.processObjects.count) process object(s) -> \(self.outputUID, privacy: .public)")
    }

    private func waitUntilAlive(_ device: AudioObjectID) {
        for _ in 0..<50 {
            let alive = CA.get(device, caAddress(kAudioDevicePropertyDeviceIsAlive), initial: UInt32(0)) ?? 0
            if alive != 0 { return }
            usleep(20_000)
        }
    }

    /// kAudioDevicePropertyIOProcStreamUsage takes a variable-length struct:
    /// { void *mIOProc; UInt32 mNumberStreams; UInt32 mStreamIsOn[mNumberStreams]; }
    private func disableHardwareInputs(aggregate: AudioObjectID, procID: AudioDeviceIOProcID, hardwareStreams: Int) {
        let total = CA.array(aggregate, caAddress(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput),
                             of: AudioObjectID.self, zero: 0).count
        guard total > hardwareStreams else { return }
        let pointerSize = MemoryLayout<UnsafeRawPointer>.size
        let header = pointerSize + MemoryLayout<UInt32>.size   // 12 bytes on arm64
        let byteCount = header + MemoryLayout<UInt32>.size * total
        let raw = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: MemoryLayout<UnsafeRawPointer>.alignment)
        defer { raw.deallocate() }
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)
        raw.storeBytes(of: unsafeBitCast(procID, to: UnsafeRawPointer.self), as: UnsafeRawPointer.self)
        raw.storeBytes(of: UInt32(total), toByteOffset: pointerSize, as: UInt32.self)

        var addr = caAddress(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput)
        var size = UInt32(byteCount)
        guard AudioObjectGetPropertyData(aggregate, &addr, 0, nil, &size, raw) == noErr else { return }
        // Sub-device streams come first; the tap's stream(s) are last.
        for i in 0..<total {
            let on: UInt32 = i < hardwareStreams ? 0 : 1
            raw.storeBytes(of: on, toByteOffset: header + i * MemoryLayout<UInt32>.size, as: UInt32.self)
        }
        let err = AudioObjectSetPropertyData(aggregate, &addr, 0, nil, UInt32(byteCount), raw)
        if err != noErr { log.error("IOProcStreamUsage set failed: \(err)") }
    }

    func stop() {
        if aggregateID.isValid, let ioProcID {
            AudioDeviceStop(aggregateID, ioProcID)
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
        }
        ioProcID = nil
        if aggregateID.isValid {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = .unknownObject
        }
        if tapID.isValid {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = .unknownObject
        }
        isRunning = false
    }

    // MARK: Real-time render (no allocation, no locks, no ObjC)

    private struct Channel {
        let ptr: UnsafeMutablePointer<Float>
        let stride: Int
        let frames: Int
    }

    @inline(__always)
    private static func locate(_ list: UnsafeMutableAudioBufferListPointer, start: Int, channel: Int) -> Channel? {
        var remaining = channel
        var b = start
        while b < list.count {
            let ch = Int(list[b].mNumberChannels)
            if ch > 0 && remaining < ch {
                guard let d = list[b].mData?.assumingMemoryBound(to: Float.self) else { return nil }
                return Channel(ptr: d + remaining, stride: ch,
                               frames: Int(list[b].mDataByteSize) / (MemoryLayout<Float>.size * ch))
            }
            remaining -= ch
            b += 1
        }
        return nil
    }

    private static func render(input: UnsafePointer<AudioBufferList>,
                               output: UnsafeMutablePointer<AudioBufferList>,
                               cfg: RenderConfig,
                               gain: GainBox) {
        let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let outList = UnsafeMutableAudioBufferListPointer(output)

        // Silence everything first; only the routed channels get audio.
        for b in outList {
            if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) }
        }

        // The tap's buffers are the last ones in the input list.
        var first = inList.count
        var covered = 0
        while first > 0 && covered < cfg.tapChannels {
            first -= 1
            covered += Int(inList[first].mNumberChannels)
        }
        guard covered > 0,
              let srcL = locate(inList, start: first, channel: 0),
              let srcR = locate(inList, start: first, channel: min(1, covered - 1)),
              let dstL = locate(outList, start: 0, channel: cfg.outL) else { return }

        let target = gain.target
        let k = cfg.coeff
        var g = gain.current
        var peak: Float = 0
        var nonZero = false

        if cfg.mono {
            let n = min(srcL.frames, srcR.frames, dstL.frames)
            for f in 0..<n {
                g += (target - g) * k
                let l = srcL.ptr[f * srcL.stride]
                let r = srcR.ptr[f * srcR.stride]
                if l != 0 || r != 0 { nonZero = true }
                let s = 0.5 * (l + r) * g
                dstL.ptr[f * dstL.stride] = s
                peak = max(peak, abs(s))
            }
        } else {
            guard let dstR = locate(outList, start: 0, channel: cfg.outR) else { return }
            let n = min(srcL.frames, srcR.frames, dstL.frames, dstR.frames)
            for f in 0..<n {
                g += (target - g) * k
                let l = srcL.ptr[f * srcL.stride]
                let r = srcR.ptr[f * srcR.stride]
                if l != 0 || r != 0 { nonZero = true }
                let outLeft = l * g
                let outRight = r * g
                dstL.ptr[f * dstL.stride] = outLeft
                dstR.ptr[f * dstR.stride] = outRight
                peak = max(peak, max(abs(outLeft), abs(outRight)))
            }
        }
        if abs(target - g) < 1e-5 { g = target }
        gain.current = g
        gain.peak = max(peak, gain.peak * 0.85)
        if nonZero && !gain.everNonZero { gain.everNonZero = true }
    }
}
