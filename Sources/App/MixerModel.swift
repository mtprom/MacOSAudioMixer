import AppKit
import CoreAudio
import Combine
import ServiceManagement
import UniformTypeIdentifiers
import os

private let log = Logger(subsystem: "com.local.SoundMixer", category: "model")

struct AppSession: Identifiable, Equatable {
    let id: String              // grouping key (bundle id of the owning app)
    var name: String
    var icon: NSImage
    var processObjects: [AudioObjectID]
    var isPlaying: Bool
    var volume: Float           // 0...1
    var muted: Bool
    /// False for apps we deliberately never tap (calling apps: tapping breaks echo cancellation).
    var isControllable: Bool
    /// Pinned apps always show (at the top), even when silent or not running.
    var isPinned: Bool = false

    static func == (a: AppSession, b: AppSession) -> Bool {
        a.id == b.id && a.name == b.name && a.processObjects == b.processObjects &&
        a.isPlaying == b.isPlaying && a.volume == b.volume && a.muted == b.muted &&
        a.isControllable == b.isControllable && a.isPinned == b.isPinned
    }
}

private struct SavedLevel: Codable {
    var volume: Float
    var muted: Bool
}

// Private libsystem call that maps helper processes (WebKit GPU process,
// Chrome Helper, etc.) to the app the user sees. Looked up dynamically so the
// app still runs if Apple ever removes it.
private let responsiblePID: (pid_t) -> pid_t = {
    typealias Fn = @convention(c) (pid_t) -> pid_t
    if let handle = dlopen(nil, RTLD_NOW),
       let sym = dlsym(handle, "responsibility_get_pid_responsible_for_pid") {
        let fn = unsafeBitCast(sym, to: Fn.self)
        return { pid in
            let r = fn(pid)
            return r > 0 ? r : pid
        }
    }
    return { $0 }
}()

/// Audio plumbing processes that should never show up as "apps".
private let hiddenProcessNames: Set<String> = [
    "coreaudiod", "audiomxd", "corespeechd", "AudioComponentRegistrar",
    "avconferenced", "callservicesd", "siriactionsd", "assistantd", "SiriNCService",
    "com.apple.siri", "com.apple.SiriTTSService", "com.apple.CoreSpeech",
    "com.apple.audio.AudioComponentRegistrar", "MediaRemoteUIService",
]
/// Apps shown but never tapped by default.
private let neverTap: Set<String> = ["com.apple.FaceTime"]
private let systemSoundsKey = "com.apple.systemsoundserverd"

@MainActor
final class MixerModel: ObservableObject {
    @Published private(set) var sessions: [AppSession] = []
    @Published var tapError: String?
    @Published private(set) var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled
    @Published var showMenuBarIcon: Bool {
        didSet { UserDefaults.standard.set(showMenuBarIcon, forKey: "showMenuBarIcon") }
    }

    let devices = DeviceManager()

    private var saved: [String: SavedLevel] = [:]
    /// Pinned app keys (bundle ids), in the order they were pinned.
    @Published private(set) var pinned: [String] = UserDefaults.standard.stringArray(forKey: "pinnedApps") ?? []
    /// Name/icon for pinned apps that aren't running, looked up once.
    private var appInfoCache: [String: (name: String, icon: NSImage)] = [:]
    private var taps: [String: AppTap] = [:]
    private var lastHeard: [String: Date] = [:]
    private var goneSince: [String: Date] = [:]
    private var failedAt: [String: Date] = [:]
    private var processListener: CAListener?
    private var timer: Timer?
    private var bag = Set<AnyCancellable>()
    private let ownPID = getpid()
    private let defaultsKey = "savedLevels.v1"

    init() {
        UserDefaults.standard.register(defaults: ["showMenuBarIcon": true])
        showMenuBarIcon = UserDefaults.standard.bool(forKey: "showMenuBarIcon")
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode([String: SavedLevel].self, from: data) {
            saved = decoded
        }
        AppTap.destroyOrphans()

        processListener = CAListener(.system, caAddress(kAudioHardwarePropertyProcessObjectList)) { [weak self] in
            MainActor.assumeIsolated { self?.refresh() }
        }
        devices.defaultOutputChanged
            .debounce(for: .milliseconds(250), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.rebuildAllTaps() }
            }
            .store(in: &bag)
        // "Is this app playing right now?" has no reliable change notification for
        // every process, so poll lightly. This also restores saved levels when an app relaunches.
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.teardownAll() }
        }
        refresh()
    }

    // MARK: Discovery

    private struct ProcInfo {
        let object: AudioObjectID
        let pid: pid_t
        let bundleID: String?
        let isOutput: Bool
    }

    private func readProcesses() -> [ProcInfo] {
        let objects = CA.array(.system, caAddress(kAudioHardwarePropertyProcessObjectList), of: AudioObjectID.self, zero: 0)
        return objects.compactMap { obj in
            guard let pid = CA.get(obj, caAddress(kAudioProcessPropertyPID), initial: pid_t(-1)), pid > 0 else { return nil }
            let bundle = CA.string(obj, caAddress(kAudioProcessPropertyBundleID)).flatMap { $0.isEmpty ? nil : $0 }
            let running = (CA.get(obj, caAddress(kAudioProcessPropertyIsRunningOutput), initial: UInt32(0)) ?? 0) != 0
            return ProcInfo(object: obj, pid: pid, bundleID: bundle, isOutput: running)
        }
    }

    private static func executablePath(_ pid: pid_t) -> String {
        var buf = [CChar](repeating: 0, count: 4096)
        return proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : ""
    }

    private func owner(of info: ProcInfo) -> (key: String, name: String, icon: NSImage)? {
        if info.pid == ownPID { return nil }
        let rpid = responsiblePID(info.pid)
        if rpid == ownPID { return nil }

        let path = Self.executablePath(info.pid)
        let exe = (path as NSString).lastPathComponent
        if hiddenProcessNames.contains(exe) { return nil }
        if let b = info.bundleID, hiddenProcessNames.contains(b) || b.hasPrefix("com.apple.siri") { return nil }

        if exe == "systemsoundserverd" || info.bundleID == systemSoundsKey {
            let icon = NSImage(systemSymbolName: "bell.fill", accessibilityDescription: "System Sounds") ?? NSImage()
            return (systemSoundsKey, "System Sounds", icon)
        }

        if let app = NSRunningApplication(processIdentifier: rpid) ?? NSRunningApplication(processIdentifier: info.pid) {
            let key = app.bundleIdentifier ?? info.bundleID ?? "pid.\(rpid)"
            if hiddenProcessNames.contains(key) { return nil }
            let name = app.localizedName ?? key
            let icon = app.icon ?? NSWorkspace.shared.icon(for: .application)
            return (key, name, icon)
        }
        // A daemon with no app. Only show it if Core Audio gave it a bundle id.
        guard let bundle = info.bundleID else { return nil }
        let icon = path.isEmpty ? NSWorkspace.shared.icon(for: .unixExecutable) : NSWorkspace.shared.icon(forFile: path)
        return (bundle, exe.isEmpty ? bundle : exe, icon)
    }

    func refresh() {
        let procs = readProcesses()
        var groups: [String: AppSession] = [:]
        let now = Date()

        for p in procs {
            guard let o = owner(of: p) else { continue }
            if groups[o.key] == nil {
                let level = saved[o.key] ?? SavedLevel(volume: 1, muted: false)
                groups[o.key] = AppSession(id: o.key, name: o.name, icon: o.icon, processObjects: [],
                                           isPlaying: false, volume: level.volume, muted: level.muted,
                                           isControllable: !neverTap.contains(o.key))
            }
            groups[o.key]!.processObjects.append(p.object)
            if p.isOutput { groups[o.key]!.isPlaying = true }
        }
        for key in groups.keys { groups[key]!.processObjects.sort() }
        for (key, g) in groups where g.isPlaying { lastHeard[key] = now }

        // Pinned apps that aren't making sound (or aren't running) still get a tile.
        let pinnedSet = Set(pinned)
        var shown = groups
        for key in pinned where shown[key] == nil {
            guard let info = appInfo(for: key) else { continue }
            let level = saved[key] ?? SavedLevel(volume: 1, muted: false)
            shown[key] = AppSession(id: key, name: info.name, icon: info.icon, processObjects: [],
                                    isPlaying: false, volume: level.volume, muted: level.muted,
                                    isControllable: !neverTap.contains(key))
        }
        for key in shown.keys { shown[key]!.isPinned = pinnedSet.contains(key) }

        // Show pinned apps, apps that played in the last 30 s, and anything the user has adjusted.
        let pinOrder = Dictionary(uniqueKeysWithValues: pinned.enumerated().map { ($1, $0) })
        let visible = shown.values.filter { g in
            let recent = lastHeard[g.id].map { now.timeIntervalSince($0) < 30 } ?? false
            return g.isPinned || g.isPlaying || recent || g.volume < 0.999 || g.muted
        }
        .sorted { a, b in
            if a.isPinned != b.isPinned { return a.isPinned }
            if a.isPinned, let ia = pinOrder[a.id], let ib = pinOrder[b.id] { return ia < ib }
            if a.isPlaying != b.isPlaying { return a.isPlaying }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }

        if visible != sessions { sessions = visible }
        syncTaps(with: groups, now: now)
        checkPermission(groups: groups, now: now)
    }

    // MARK: Taps

    private func effectiveGain(_ s: AppSession) -> Float { s.muted ? 0 : s.volume }

    /// Tap only apps whose level isn't 100%, so untouched apps keep their native, zero-latency path.
    private func syncTaps(with groups: [String: AppSession], now: Date) {
        let outputID = devices.defaultOutput
        guard outputID.isValid, let outputUID = CA.deviceUID(outputID) else { return }

        var wanted: [String: AppSession] = [:]
        for (key, g) in groups where g.isControllable && effectiveGain(g) < 0.999 { wanted[key] = g }

        for (key, tap) in taps where wanted[key] == nil {
            if groups[key] == nil {
                // App's audio processes vanished (quit, or a helper restarting): keep the tap
                // for a grace period so a quick relaunch doesn't blip at full volume.
                let since = goneSince[key] ?? now
                goneSince[key] = since
                if now.timeIntervalSince(since) < 30 { continue }
            }
            tap.stop()
            taps[key] = nil
            goneSince[key] = nil
        }

        for (key, g) in wanted {
            goneSince[key] = nil
            if let tap = taps[key] {
                if tap.processObjects == g.processObjects && tap.outputID == outputID {
                    tap.gain.target = effectiveGain(g)
                    continue
                }
                tap.stop()
                taps[key] = nil
            }
            if let failed = failedAt[key], now.timeIntervalSince(failed) < 10 { continue }   // back off
            let tap = AppTap(processObjects: g.processObjects, outputID: outputID, outputUID: outputUID,
                             initialGain: effectiveGain(g))
            do {
                try tap.start()
                taps[key] = tap
                failedAt[key] = nil
            } catch {
                failedAt[key] = now
                log.error("tap for \(key, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                tapError = "Couldn't control \(g.name) (\(error))."
            }
        }
    }

    /// A missing "System Audio Recording" permission doesn't fail any call:
    /// the tap just delivers silence. Detect that pattern.
    private func checkPermission(groups: [String: AppSession], now: Date) {
        var suspicious = false
        var healthy = false
        for (key, tap) in taps {
            if tap.gain.everNonZero { healthy = true; continue }
            if groups[key]?.isPlaying == true && now.timeIntervalSince(tap.startedAt) > 4 { suspicious = true }
        }
        if healthy {
            if tapError != nil { tapError = nil }
        } else if suspicious {
            let msg = "Sound Mixer can't hear apps yet. Allow it under System Settings › Privacy & Security › Screen & System Audio Recording, then reopen it."
            if tapError != msg { tapError = msg }
        }
    }

    private func rebuildAllTaps() {
        log.info("output changed; rebuilding taps")
        teardownAll()
        failedAt.removeAll()
        refresh()
    }

    private func teardownAll() {
        for tap in taps.values { tap.stop() }
        taps.removeAll()
        goneSince.removeAll()
    }

    // MARK: Queries for the UI

    /// Current output peak (0...1+) for an app; 0 when the app isn't tapped.
    func peak(for id: String) -> Float { taps[id]?.gain.peak ?? 0 }
    func isTapped(_ id: String) -> Bool { taps[id] != nil }

    // MARK: User actions

    func setVolume(_ volume: Float, for id: String) {
        guard let i = sessions.firstIndex(where: { $0.id == id }), sessions[i].isControllable else { return }
        sessions[i].volume = min(max(volume, 0), 1)
        if volume > 0.001 { sessions[i].muted = false }
        persist(sessions[i])
        let g = effectiveGain(sessions[i])
        if let tap = taps[id] { tap.gain.target = g }   // live, no rebuild while dragging
        if (taps[id] == nil) != (g >= 0.999) { refresh() }
    }

    func toggleMute(_ id: String) {
        guard let i = sessions.firstIndex(where: { $0.id == id }), sessions[i].isControllable else { return }
        sessions[i].muted.toggle()
        persist(sessions[i])
        refresh()
    }

    // MARK: Pinning

    func isPinned(_ id: String) -> Bool { pinned.contains(id) }

    func togglePin(_ id: String) {
        if let i = pinned.firstIndex(of: id) {
            pinned.remove(at: i)
        } else {
            if let s = sessions.first(where: { $0.id == id }) { appInfoCache[id] = (s.name, s.icon) }
            pinned.append(id)
        }
        UserDefaults.standard.set(pinned, forKey: "pinnedApps")
        refresh()
    }

    /// Name and icon for an app that isn't currently running.
    private func appInfo(for key: String) -> (name: String, icon: NSImage)? {
        if let cached = appInfoCache[key] { return cached }
        var info: (name: String, icon: NSImage)?
        if key == systemSoundsKey {
            info = ("System Sounds", NSImage(systemSymbolName: "bell.fill", accessibilityDescription: "System Sounds") ?? NSImage())
        } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: key) {
            let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
            info = (name, NSWorkspace.shared.icon(forFile: url.path))
        }
        if let info { appInfoCache[key] = info }
        return info
    }

    /// True when every app that can be controlled is muted.
    var allMuted: Bool {
        let controllable = sessions.filter(\.isControllable)
        return !controllable.isEmpty && controllable.allSatisfy(\.muted)
    }

    /// Mutes every app, or unmutes them all if they're already all muted.
    func toggleMuteAll() {
        let target = !allMuted
        for i in sessions.indices where sessions[i].isControllable {
            sessions[i].muted = target
            persist(sessions[i])
        }
        refresh()
    }

    func resetAll() {
        saved.removeAll()
        save()
        teardownAll()
        refresh()
    }

    private func persist(_ s: AppSession) {
        if s.volume >= 0.999 && !s.muted { saved[s.id] = nil }
        else { saved[s.id] = SavedLevel(volume: s.volume, muted: s.muted) }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            log.error("launch at login: \(error.localizedDescription, privacy: .public)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func openPrivacySettings() {
        let urls = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
        ]
        for s in urls {
            if let url = URL(string: s), NSWorkspace.shared.open(url) { return }
        }
    }

    func openSoundSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
}
