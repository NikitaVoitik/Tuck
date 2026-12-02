import AppKit
import ScreenCaptureKit

/// While Tuck has macOS's overflow expanded (to capture hidden icons live, or to move one), the
/// hidden icons are drawn in the menu bar left of the notch. Rather than stretching the notch
/// panel over that whole stretch, a still image of the bar as it looked *just before* is laid
/// over it: the menu bar looks unchanged, the panel keeps its normal size, and the live capture
/// (which leaves Tuck's own windows out) still sees the real icons underneath.
@MainActor
final class MenuBarFreeze {
    private let window: NSPanel
    private let view = NSView()
    private(set) var isShown = false
    private var generation = 0
    /// The frozen picture and where it is (AX points), for `preview`.
    private var image: CGImage?
    private var area: CGRect = .zero

    init() {
        window = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        window.isOpaque = true
        window.backgroundColor = .clear
        window.hasShadow = false
        // Above the menu bar and the « cover, below the notch panel (mainMenu + 3).
        window.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.contentView = view
        // Layer-hosting (Tuck owns the layer), not layer-backed: changes go to the window server
        // as soon as they're committed. A layer-backed view's changes wait for AppKit's display
        // pass, which can't run while a pointer hold waits in its own run loop mode, so the
        // preview showed only after the move it was meant to cover.
        let host = CALayer()
        host.contentsGravity = .resize
        view.layer = host
        view.wantsLayer = true
    }

    /// Freezes `area` (AX coords) of `screen`. Returns false if it couldn't capture (no Screen
    /// Recording), in which case nothing is shown.
    func freeze(_ area: CGRect, on screen: NSScreen, recentEnough maxAge: TimeInterval = 0) async -> Bool {
        guard LiveMenuBarStream.hasPermission, area.width > 0,
              let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        else { return false }
        // A picture taken a moment ago: shown at once, without waiting for a capture.
        if maxAge > 0, let snap = snapshot, snap.display == id, Date().timeIntervalSince(snap.at) <= maxAge,
           snap.area.minX <= area.minX + 0.5, snap.area.maxX >= area.maxX - 0.5,
           abs(snap.area.minY - area.minY) < 0.5, abs(snap.area.height - area.height) < 0.5 {
            let s = CGFloat(snap.image.width) / snap.area.width
            let crop = CGRect(x: ((area.minX - snap.area.minX) * s).rounded(), y: 0,
                              width: (area.width * s).rounded(), height: CGFloat(snap.image.height))
            if let image = snap.image.cropping(to: crop) {
                show(image, area, on: screen)
                return true
            }
        }
        guard let captured = await capture(area) else { return false }
        show(captured, area, on: screen)
        return true
    }

    private func show(_ image: CGImage, _ area: CGRect, on screen: NSScreen) {
        generation += 1
        let root = view.layer
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root?.removeAllAnimations()
        root?.opacity = 1
        root?.sublayers?.forEach { $0.removeFromSuperlayer() }
        root?.contents = image
        root?.contentsScale = screen.backingScaleFactor
        CATransaction.commit()
        self.image = image
        self.area = area
        let frame = CGRect(x: area.minX, y: NSScreen.primaryHeight - area.maxY, width: area.width, height: area.height)
        if standing {
            // Already on screen (see standBy): only its contents change, which shows at once.
            if window.frame != frame { window.setFrame(frame, display: false) }
        } else {
            window.alphaValue = 1
            window.isOpaque = true
            window.setFrame(frame, display: true)
            window.orderFrontRegardless()
        }
        isShown = true
    }

    /// While choosing icons, the window stays on screen, empty and see-through, above everything
    /// macOS draws during a drag: bringing a window on screen takes the window server ~0.3 s,
    /// which is how late the bar would otherwise answer a click. `area` (AX) is the bar right of
    /// the notch panel; nil ends it.
    private(set) var standing = false

    func standBy(over area: CGRect?) {
        if let area {
            standing = true
            window.isOpaque = false
            window.alphaValue = 1
            window.level = Self.aboveDrags
            if !isShown {
                view.layer?.contents = nil
                view.layer?.sublayers?.forEach { $0.removeFromSuperlayer() }
                window.setFrame(CGRect(x: area.minX, y: NSScreen.primaryHeight - area.maxY, width: area.width, height: area.height), display: false)
            }
            window.orderFrontRegardless()
        } else {
            standing = false
            window.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1)
            if !isShown { window.orderOut(nil); window.isOpaque = true }
        }
    }

    /// A picture of the bar taken ahead of time (see `takeSnapshot`).
    private var snapshot: (image: CGImage, area: CGRect, display: CGDirectDisplayID, at: Date)?

    /// Captures `area` now and keeps it, so the next `freeze(recentEnough:)` can show it without
    /// waiting (a capture takes 0.1–0.3 s under load). Skipped while frozen (the picture would be
    /// of Tuck's own still image… it's left out, but the bar under it is mid-move).
    func takeSnapshot(_ area: CGRect, on screen: NSScreen) async {
        guard !isShown, Date() >= fadeEnds, LiveMenuBarStream.hasPermission, area.width > 0,
              let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
              let image = await capture(area), !isShown else { return }
        snapshot = (image, area, id, Date())
    }

    /// Forget the picture (the bar changed: a move finished).
    func dropSnapshot() { snapshot = nil }

    /// The screen as composited, unfiltered. A capture that leaves windows out re-renders the
    /// menu bar's glass lighter than it is on screen (the still picture showed as a lighter patch),
    /// so nothing is left out: Tuck's still-image window is see-through whenever a picture is
    /// taken (after a fade-out has ended), and the panel and « cover belong in the picture.
    private func capture(_ area: CGRect) async -> CGImage? {
        let wait = fadeEnds.timeIntervalSinceNow
        if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
        return await SafeCapture.image(in: area)
    }

    /// While the previous picture fades out it's still on screen, so no capture before this.
    private var fadeEnds = Date.distantPast

    /// - Parameter fade: cross-fade to the real bar (the result of a move) instead of cutting.
    func thaw(fade: Bool = false) {
        guard isShown else { return }
        isShown = false
        raise(false)
        let gen = generation
        if fade { fadeEnds = Date().addingTimeInterval(0.25) }
        func clear() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            view.layer?.contents = nil
            view.layer?.sublayers?.forEach { $0.removeFromSuperlayer() }
            view.layer?.opacity = 1
            CATransaction.commit()
        }
        if standing {
            // Fade the picture, not the window (which stays on screen, see standBy).
            guard fade, let root = view.layer else { clear(); return }
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.generation == gen, !self.isShown else { return } // frozen again meanwhile
                    clear()
                }
            }
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = 1
            a.toValue = 0
            a.duration = 0.2
            a.timingFunction = CAMediaTimingFunction(name: .easeOut)
            root.opacity = 0
            root.add(a, forKey: "thaw")
            CATransaction.commit()
            CATransaction.flush()
            return
        }
        guard fade else {
            window.orderOut(nil)
            clear()
            return
        }
        // An opaque window doesn't blend while fading (it flashes light): blend for the fade.
        window.isOpaque = false
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == gen, !self.isShown else { return } // frozen again meanwhile
                if self.standing { self.window.alphaValue = 1; clear(); return }
                self.window.orderOut(nil)
                self.window.alphaValue = 1
                self.window.isOpaque = true
                clear()
            }
        })
    }

    /// While Tuck drags an icon, macOS draws it following the drag (and flying into place) in a
    /// window above ordinary ones. The still image goes above that, so none of it shows.
    func raise(_ on: Bool) {
        window.level = on || standing ? Self.aboveDrags : NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1)
    }

    static let aboveDrags = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.draggingWindow)) + 1)


}
