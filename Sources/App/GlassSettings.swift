import SwiftUI
import AppKit
import os

private let log = Logger(subsystem: "com.local.SoundMixer", category: "glass")

/// How glassy the panel looks: 0 = ultra clear … 0.5 = macOS default … 1 = fully tinted.
///
/// macOS 26.1 (Clear/Tinted) and macOS 27 (the Liquid Glass slider in
/// System Settings › Appearance) don't apply that setting to custom glass
/// in borderless panels, and there's no public API to read it. So we look
/// for it in the user's preferences ourselves, and fall back to a level the
/// user picks from the menu bar icon's right-click menu.
@MainActor
final class GlassSettings: ObservableObject {
    static let shared = GlassSettings()

    @Published var followSystem: Bool {
        didSet { UserDefaults.standard.set(followSystem, forKey: "glass.followSystem") }
    }
    @Published var manualLevel: Double {
        didSet { UserDefaults.standard.set(manualLevel, forKey: "glass.manualLevel") }
    }

    /// The blurred layer behind the modules (Control Center has one too).
    enum Backdrop: String, CaseIterable {
        case controlCenter, frosted, dark, none
        var title: String {
            switch self {
            case .controlCenter: return "Control Center"
            case .frosted: return "Frosted"
            case .dark: return "Dark"
            case .none: return "None"
            }
        }
        var material: NSVisualEffectView.Material? {
            switch self {
            case .controlCenter: return nil   // drawn by BackdropBlur (plain blur, no frosting)
            case .frosted: return .popover
            case .dark: return .hudWindow
            case .none: return nil
            }
        }
    }
    @Published var backdrop: Backdrop {
        didSet { UserDefaults.standard.set(backdrop.rawValue, forKey: "glass.backdrop") }
    }
    /// How strong the Control Center backdrop is: 0 = no blur … 1 = heavy blur.
    @Published var backdropStrength: Double {
        didSet { UserDefaults.standard.set(backdropStrength, forKey: "glass.backdropStrength.v3") }
    }
    /// The system setting, if we could find it.
    @Published private(set) var systemLevel: Double?
    @Published private(set) var systemKey: String?

    var level: Double { followSystem ? (systemLevel ?? 0.5) : manualLevel }

    static let presets: [(String, Double)] = [
        ("Ultra Clear", 0.0), ("Clear", 0.25), ("Medium", 0.5), ("Tinted", 0.75), ("Fully Tinted", 1.0),
    ]

    private init() {
        UserDefaults.standard.register(defaults: ["glass.followSystem": true, "glass.manualLevel": 0.25,
                                                  "glass.backdrop": Backdrop.controlCenter.rawValue,
                                                  "glass.backdropStrength.v3": 0.29])
        followSystem = UserDefaults.standard.bool(forKey: "glass.followSystem")
        manualLevel = UserDefaults.standard.double(forKey: "glass.manualLevel")
        backdrop = Backdrop(rawValue: UserDefaults.standard.string(forKey: "glass.backdrop") ?? "") ?? .controlCenter
        backdropStrength = UserDefaults.standard.double(forKey: "glass.backdropStrength.v3")
        refresh()
        // System Settings posts these when appearance-related preferences change.
        // AppKit posts this locally when the Liquid Glass setting changes.
        NotificationCenter.default.addObserver(forName: Notification.Name("NSGlassEffectDiffusionDidChangeNotification"),
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        for name in ["AppleInterfaceThemeChangedNotification", "AppleColorPreferencesChangedNotification"] {
            DistributedNotificationCenter.default().addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
    }

    // MARK: Reading the system setting

    /// macOS 27 slider: `NSGlassTintAmount` (0 clear … 1 tinted; missing = 0.5,
    /// sometimes stored as a string). macOS 26.1 toggle: `NSGlassDiffusionSetting`
    /// (0 clear, 1 tinted), with `NSLiquidGlassSetting` as an older spelling.
    /// Undocumented: found by reverse engineering (Chromium, NXKit, Cmdr).
    func refresh() {
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
        let found = Self.readSystemLevel()
        if systemLevel != found?.level { systemLevel = found?.level }
        if systemKey != found?.key { systemKey = found?.key }
        writeDiagnostics(found)
    }

    private static func readSystemLevel() -> (key: String, level: Double)? {
        let defaults = UserDefaults.standard   // includes NSGlobalDomain
        if let v = number(defaults.object(forKey: "NSGlassTintAmount")) {
            return ("NSGlassTintAmount", min(max(v, 0), 1))
        }
        for key in ["NSGlassDiffusionSetting", "NSLiquidGlassSetting"] {
            if let v = number(defaults.object(forKey: key)) { return (key, v >= 1 ? 0.75 : 0.25) }
        }
        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 {
            return ("NSGlassTintAmount (not set: system default)", 0.5)
        }
        return nil
    }

    private static func number(_ value: Any?) -> Double? {
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    /// While developing, record what we read next to the project so it can be
    /// checked. Only written if that folder exists.
    private func writeDiagnostics(_ found: (key: String, level: Double)?) {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Developer/SoundMixer")
        guard FileManager.default.fileExists(atPath: dir.path) else { return }
        let text = """
        Sound Mixer glass diagnostics — \(Date())
        system: \(found.map { "\($0.key) = \($0.level)" } ?? "not found")
        followSystem: \(followSystem)  manualLevel: \(manualLevel)  effective level: \(level)

        """
        try? text.write(to: dir.appendingPathComponent("glass-keys.txt"), atomically: true, encoding: .utf8)
        log.info("glass level \(self.level, privacy: .public) from \(found?.key ?? "none", privacy: .public)")
    }

    // MARK: Turning the level into glass

    /// Most of the slider (clear through the macOS default) uses Apple's
    /// `.clear` glass over the dimmed backdrop, as Apple recommends for clear
    /// glass; the tinted end switches to `.regular` with a growing tint.
    func glass(dark: Bool, interactive: Bool = false) -> Glass {
        let l = min(max(level, 0), 1)
        let useClear = l < 0.6
        var g: Glass = useClear ? .clear : .regular
        let tint = useClear ? 0 : (l - 0.6) * 0.6
        if tint > 0.01 {
            g = g.tint((dark ? Color.black : Color.white).opacity(tint))
        }
        return interactive ? g.interactive() : g
    }

    /// Extra dimming on top of the backdrop, only toward the tinted end of the slider.
    var backdropDim: Double { max(0, min(level, 1) - 0.6) * 0.5 }

    /// Control Center backdrop: plain blur whose strength and dimming follow the slider.
    private var clampedStrength: Double { min(max(backdropStrength, 0), 1) }
    var ccBlurRadius: CGFloat { CGFloat(12 * clampedStrength) }
    var ccSaturation: CGFloat { CGFloat(1 + 0.5 * clampedStrength) }
    var ccDim: Double { clampedStrength * clampedStrength * (0.05 + 0.15 * min(max(level, 0), 1)) }
}
