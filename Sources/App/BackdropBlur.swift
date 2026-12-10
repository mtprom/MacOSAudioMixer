import AppKit
import SwiftUI
import QuartzCore

/// A see-through blur of whatever is behind the window, like Control Center's
/// backdrop: just a Gaussian blur plus a little saturation and dimming, no
/// frosted tint. NSVisualEffectView's materials all add their own frosting,
/// which is why they look too opaque.
///
/// Uses Core Animation's private CABackdropLayer/CAFilter (the same thing the
/// Dock, Control Center and apps like DockDoor use). If those classes are ever
/// missing it falls back to the lightest public material.
final class BackdropBlurView: NSView {
    var blurRadius: CGFloat = 14 { didSet { applyFilters() } }
    var saturation: CGFloat = 1.7 { didSet { applyFilters() } }
    var cornerRadius: CGFloat = 34 { didSet { layer?.cornerRadius = cornerRadius } }

    private var backdrop: CALayer?
    private var fallback: NSVisualEffectView?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setUp()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setUp()
    }

    private func setUp() {
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        guard let backdropClass = NSClassFromString("CABackdropLayer") as? CALayer.Type,
              NSClassFromString("CAFilter") != nil else {
            let v = NSVisualEffectView(frame: bounds)
            v.material = .fullScreenUI
            v.blendingMode = .behindWindow
            v.state = .active
            v.autoresizingMask = [.width, .height]
            addSubview(v)
            fallback = v
            return
        }
        let b = backdropClass.init()
        b.frame = bounds
        b.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        // Sample what's behind the window (other apps, the desktop), at full resolution.
        b.setValue(true, forKey: "windowServerAware")
        b.setValue(1.0, forKey: "scale")
        b.setValue(false, forKey: "disablesOccludedBackdropBlurs")
        layer?.addSublayer(b)
        backdrop = b
        applyFilters()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdrop?.frame = bounds
        CATransaction.commit()
    }

    private func applyFilters() {
        guard let backdrop else { return }
        var filters: [Any] = []
        if let blur = Self.filter("gaussianBlur") {
            blur.setValue(blurRadius, forKey: "inputRadius")
            blur.setValue(true, forKey: "inputNormalizeEdges")
            filters.append(blur)
        }
        if let sat = Self.filter("colorSaturate") {
            sat.setValue(saturation, forKey: "inputAmount")
            filters.append(sat)
        }
        backdrop.filters = filters
    }

    private static func filter(_ type: String) -> NSObject? {
        guard let cls = NSClassFromString("CAFilter") as? NSObject.Type else { return nil }
        let sel = NSSelectorFromString("filterWithType:")
        guard cls.responds(to: sel), let result = cls.perform(sel, with: type) else { return nil }
        return result.takeUnretainedValue() as? NSObject
    }
}

struct BackdropBlur: NSViewRepresentable {
    var radius: CGFloat
    var blur: CGFloat
    var saturation: CGFloat

    func makeNSView(context: Context) -> BackdropBlurView {
        let v = BackdropBlurView()
        v.cornerRadius = radius
        v.blurRadius = blur
        v.saturation = saturation
        return v
    }

    func updateNSView(_ v: BackdropBlurView, context: Context) {
        if v.cornerRadius != radius { v.cornerRadius = radius }
        if v.blurRadius != blur { v.blurRadius = blur }
        if v.saturation != saturation { v.saturation = saturation }
    }
}
