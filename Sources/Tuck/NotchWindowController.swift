import AppKit
import Combine
import SwiftUI

@_silgen_name("CGSMainConnectionID") private func CGSMainConnectionID() -> Int32
@_silgen_name("CGSOrderWindow") private func CGSOrderWindow(_ cid: Int32, _ wid: UInt32, _ mode: Int32, _ relativeTo: UInt32) -> Int32

final class NotchPanel: NSPanel {
    init(frame: CGRect) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        isMovable = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// SwiftUI's accessibility hit-testing can crash mid-animation (seen on macOS 27) when any
    /// AX client asks what's at a point over the panel. Answer at the view level instead.
    override func accessibilityHitTest(_ point: NSPoint) -> Any? { self }
}

/// A tiny, practically invisible window sitting exactly over the notch. Its tracking area is
/// how we learn the pointer arrived — no global mouse monitor runs while the notch is closed.
final class HotZoneView: NSView {
    var onEnter: () -> Void = {}
    var onExit: () -> Void = {}
    private var area: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let a = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(a)
        area = a
    }
    override func mouseEntered(with event: NSEvent) { onEnter() }
    override func mouseExited(with event: NSEvent) { onExit() }
    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0, alpha: 0.01).setFill() // non-zero alpha so the window server routes the pointer to us
        dirtyRect.fill()
    }
}

@MainActor
final class NotchWindowController {
    let model: NotchModel
    private let panel: NotchPanel
    private let hotWindow: NSPanel
    private let hotView = HotZoneView()
    private var openTimer: Timer?
    private var closeTimer: Timer?
    /// Bumped on every open: a close timer armed in an earlier session never closes this one.
    private var openSession = 0
    private var monitors: [Any] = []
    private var bag: Set<AnyCancellable> = []

    var onPrepareOpen: () -> Void = {}
    var onWillOpen: () -> Void = {}
    private var orderOutWork: DispatchWorkItem?
    var onDidClose: () -> Void = {}

    var hoverDelay: TimeInterval = 0.06
    /// Keeps the notch open while Tuck itself moves the pointer (synthetic clicks and ⌘-drags).
    /// Event monitors run a moment after the events, so the hold outlasts the flag by a bit.
    var holdOpen = false {
        didSet {
            guard !holdOpen else { return }
            holdUntil = Date().addingTimeInterval(0.35)
            // The pointer may have left while held, and no further move event may come: look again.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                MainActor.assumeIsolated { if let self, self.model.isOpen { self.pointerMoved() } }
            }
        }
    }
    private var holdUntil = Date.distantPast
    private var isHeld: Bool { holdOpen || Date() < holdUntil }
    /// Opened by a click (status icon, menu) rather than by hovering: the pointer isn't over the
    /// notch, so don't close just because it's elsewhere. Clicking outside still closes.
    private var sticky = false

    init(model: NotchModel) {
        self.model = model
        panel = NotchPanel(frame: model.closedWindowFrame)
        let host = FirstMouseHostingView(rootView: NotchRootView(model: model))
        host.sizingOptions = []
        panel.contentView = host
        panel.ignoresMouseEvents = true

        hotWindow = NSPanel(contentRect: model.hotRect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        hotWindow.isOpaque = false
        hotWindow.backgroundColor = .clear
        hotWindow.hasShadow = false
        hotWindow.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 2)
        hotWindow.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        hotWindow.contentView = hotView
        hotView.onEnter = { [weak self] in self?.pointerEnteredHotZone() }
        hotView.onExit = { [weak self] in self?.pointerLeftHotZone() }

        // The panel only exists on screen while open (or closing). When closed, the hardware
        // notch is all there is to see, and nothing of ours overlaps the menu bar.
        hotWindow.orderFrontRegardless()

        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensChanged() }
        }

        // Keep the hot zone on screen (see ensureHotZone). Every one of these is a moment macOS
        // may have hidden or restored windows behind AppKit's back.
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
                MainActor.assumeIsolated { self?.ensureHotZone(n.name.rawValue) }
            }
        }
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.ensureHotZone("unlock") }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: hotWindow, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.ensureHotZone("occlusion") }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeOcclusionStateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.ensureHotZone("app occlusion") }
        }

    }

    // MARK: Geometry

    func screensChanged() {
        guard let screen = NotchGeometry.preferredScreen() else { return }
        model.geometry = NotchGeometry(screen: screen)
        layoutWindows()
        ensureHotZone("screens")
    }

    // MARK: Hot zone health

    private var hotZoneRetry: Timer?
    private var checkInFlight = false

    /// Test hook: pretend macOS refuses our windows until then.
    var debugBlockedUntil = Date.distantPast

    private func isOnScreen(_ w: NSWindow) -> Bool {
        if Date() < debugBlockedUntil { return false }
        let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(w.windowNumber)) as? [[String: Any]]
        return (info?.first?[kCGWindowIsOnscreen as String] as? Bool) == true
    }

    /// macOS refuses to show Tuck's windows at all (Screen Time Downtime hides every app that
    /// isn't Always Allowed). Hovering can't work then, so the app steps aside (see AppController).
    private(set) var isBlocked = false { didSet { if isBlocked != oldValue { onBlockedChange(isBlocked) } } }
    var onBlockedChange: (Bool) -> Void = { _ in }

    private static var screenIsLocked: Bool {
        let d = CGSessionCopyCurrentDictionary() as? [String: Any]
        return (d?["CGSSessionScreenIsLocked"] as? Bool) == true
    }

    /// macOS can take an app's windows off screen without telling AppKit (Screen Time Downtime
    /// does this to every app bundle that isn't Always Allowed). AppKit still believes the hot
    /// zone is visible, so nothing would ever order it back in and hovering the notch would
    /// silently stop working, even after Downtime ends. Ask the window server, and re-show it if
    /// needed. While macOS keeps refusing, retry once a minute (a timer that exists only then).
    func ensureHotZone(_ why: String) {
        guard !isOnScreen(hotWindow) else { recovered(why); return }
        // Re-ordering the window itself changes occlusion, which calls back here: one attempt at
        // a time, and once blocked, occlusion changes alone don't retry (the timer and the
        // wake/unlock/space events do).
        guard !checkInFlight, !(isBlocked && why.hasSuffix("occlusion")) else { return }
        checkInFlight = true
        hotWindow.setFrame(model.hotRect, display: false)
        hotWindow.orderOut(nil)
        hotWindow.orderFrontRegardless()
        // Ordering in is asynchronous in the window server: judge a moment later.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.checkInFlight = false
                if self.isOnScreen(self.hotWindow) { dlog("hot zone was off screen (\(why)); re-shown"); self.recovered(why); return }
                // While the screen is locked nothing is shown anyway; unlocking checks again.
                if !Self.screenIsLocked, !self.isBlocked {
                    dlog("hot zone: macOS won't show Tuck's windows (\(why)), e.g. Screen Time Downtime")
                    self.isBlocked = true
                }
                guard self.hotZoneRetry == nil else { return }
                let t = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.ensureHotZone("retry") }
                }
                t.tolerance = 15
                self.hotZoneRetry = t
            }
        }
    }

    private func recovered(_ why: String) {
        if hotZoneRetry != nil || isBlocked { dlog("hot zone back on screen (\(why))") }
        hotZoneRetry?.invalidate(); hotZoneRetry = nil
        isBlocked = false
    }

    /// Test hook: takes the hot zone off screen behind AppKit's back, like macOS did.
    func debugHideHotZoneBehindAppKit() {
        _ = CGSOrderWindow(CGSMainConnectionID(), UInt32(hotWindow.windowNumber), 0, 0)
        dlog("debug: hot zone ordered out via CGS; on screen=\(isOnScreen(hotWindow))")
    }

    private func layoutWindows() {
        hotWindow.setFrame(model.hotRect, display: true)
        if model.isOpen { growIfNeeded() }
    }

    /// The window only ever grows while open (symmetrically around the notch, top-anchored, so
    /// the SwiftUI content never shifts). It's ordered out after closing instead of shrunk.
    func growIfNeeded() {
        let target = model.openWindowFrame
        let current = panel.frame
        guard target.width > current.width + 0.5 || target.height > current.height + 0.5 else { return }
        let w = max(target.width, current.width), h = max(target.height, current.height)
        let f = model.geometry.screenFrame
        panel.setFrame(CGRect(x: f.midX - w / 2, y: f.maxY - h, width: w, height: h), display: true)
    }

    /// The panel's frame in AX (top-left) coordinates while it's on screen, else nil.
    /// While Tuck drags an icon: above macOS's drag image (and the still image of the bar), so
    /// the icon macOS draws following the drag doesn't show over the panel.
    func raiseAboveDrags(_ on: Bool) {
        panel.level = on ? NSWindow.Level(rawValue: MenuBarFreeze.aboveDrags.rawValue + 1)
                         : NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
    }

    var coveredAXRect: CGRect? {
        panel.isVisible ? NSScreen.toAX(panel.frame) : nil
    }

    /// Lets a synthetic click pass through the open panel to the menu bar beneath it.
    func setPassthrough(_ on: Bool) {
        panel.ignoresMouseEvents = on || !model.isOpen || closing
    }

    // MARK: Hover state machine

    private func pointerEnteredHotZone() {
        guard !model.isOpen else { return }
        openTimer?.invalidate()
        openTimer = Timer.scheduledTimer(withTimeInterval: hoverDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // The pointer may have left without an exit event (e.g. macOS hid the hot zone
                // meanwhile): opening then would leave a panel nobody is pointing at.
                guard self.model.hotRect.insetBy(dx: -2, dy: -2).contains(NSEvent.mouseLocation) else { return }
                self.open(sticky: false)
            }
        }
    }

    private func pointerLeftHotZone() {
        guard !model.isOpen else { return }
        openTimer?.invalidate()
    }

    static let openAnimation = Animation.spring(response: 0.4, dampingFraction: 0.8)
    static let closeAnimation = Animation.spring(response: 0.3, dampingFraction: 1.0)

    func open(sticky: Bool = true) {
        guard !model.isOpen else { return }
        self.sticky = sticky
        openTimer?.invalidate()
        orderOutWork?.cancel()
        closeTimer?.invalidate()
        closeTimer = nil
        openSession += 1
        onPrepareOpen()
        // Size and place the window for the final state *before* anything animates.
        let target = model.openWindowFrame
        if !panel.isVisible || panel.frame != target {
            if panel.isVisible { growIfNeeded() } else { panel.setFrame(target, display: false) }
        }
        panel.ignoresMouseEvents = false
        panel.orderFrontRegardless()
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        // Start from the hardware notch on the next runloop turn so the first frame is the closed shape.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            withAnimation(Self.openAnimation) { self.model.phase = .open }
            self.onWillOpen()
            // The pointer may have left between the hover and now, before closing could be armed.
            self.pointerMoved()
        }
        installOpenMonitors()
        // Diagnostics: macOS can refuse to show an app's windows at all (seen on macOS 27 for every
        // app bundle at once, e.g. under a system-wide restriction). Say so instead of failing silently.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.model.isOpen else { return }
            let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(self.panel.windowNumber)) as? [[String: Any]]
            if info?.first?[kCGWindowIsOnscreen as String] == nil {
                dlog("open: macOS isn't showing Tuck's window (not on screen) — a system-wide restriction?")
            }
        }
    }

    /// Runs before the close animation starts (e.g. to put the menu bar back underneath while
    /// the panel still covers it); call the continuation to animate the close.
    var beforeClose: ((@escaping () -> Void) -> Void)?
    private var closing = false

    /// Debug only (the "pin" command, for measuring): nothing closes the notch.
    var debugPinned = false

    func close(animated: Bool = true) {
        guard model.phase != .closed, !closing, !debugPinned else { return }
        closeTimer?.invalidate()
        closeTimer = nil
        openTimer?.invalidate()
        removeMonitors()
        panel.ignoresMouseEvents = true
        guard let beforeClose else { finishClose(animated: animated); return }
        closing = true
        beforeClose { [weak self] in
            guard let self else { return }
            self.closing = false
            self.finishClose(animated: animated)
        }
    }

    private func finishClose(animated: Bool) {
        guard model.phase != .closed else { return }
        closeTimer?.invalidate()
        closeTimer = nil
        panel.ignoresMouseEvents = true
        withAnimation(animated ? Self.closeAnimation : .linear(duration: 0)) {
            model.phase = .closed
            model.hoveredID = nil
            model.hoveredControl = nil
            model.pressedControl = nil
        }
        onDidClose()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.model.isOpen else { return }
            self.panel.orderOut(nil)
            self.model.minOpenWidth = 0
            self.ensureHotZone("close")
        }
        orderOutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (animated ? 0.4 : 0), execute: work)
    }

    // While open we watch the pointer to know when it leaves, and which tile it's over.
    private func installOpenMonitors() {
        removeMonitors()
        let moved: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        if let g = NSEvent.addGlobalMonitorForEvents(matching: moved, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.pointerMoved() }
        }) { monitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: moved, handler: { [weak self] e in
            MainActor.assumeIsolated {
                guard let self else { return }
                if e.type == .leftMouseDragged, let slider = self.activeSlider {
                    let at = e.window.map { $0.convertPoint(toScreen: e.locationInWindow) } ?? NSEvent.mouseLocation
                    slider.onChange(self.fraction(of: at, in: slider.frame), false)
                }
                self.pointerMoved()
            }
            return e
        }) { monitors.append(l) }
        // Scrolling over a list that scrolls (NotchScrollList) moves its rows.
        if let l = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel, handler: { [weak self] e in
            guard let self, e.window === self.panel else { return e }
            let at = e.window.map { $0.convertPoint(toScreen: e.locationInWindow) } ?? NSEvent.mouseLocation
            let dy = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY : e.scrollingDeltaY * 16 // a wheel counts lines
            let handled = MainActor.assumeIsolated { self.scroll(dy, at: at) }
            return handled ? nil : e
        }) { monitors.append(l) }
        // Clicks on tiles and controls (handled here so they work although the panel never becomes key).
        if let l = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp], handler: { [weak self] e in
            guard let self else { return e }
            let synthetic = e.cgEvent?.getIntegerValueField(.eventSourceUserData) == DragGuard.syntheticMarker
            // Where the click happened (not where the cursor is now: a delivered held-back click
            // is handled after the cursor has moved on).
            let at = e.window.map { $0.convertPoint(toScreen: e.locationInWindow) } ?? NSEvent.mouseLocation
            let handled = MainActor.assumeIsolated { self.handleClick(type: e.type, at: at, flags: e.modifierFlags, window: e.window, synthetic: synthetic) }
            return handled ? nil : e
        }) { monitors.append(l) }
        // Clicking anywhere else closes.
        if let g = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] e in
            // Tuck's own synthetic clicks (overflow toggle, ⌘-drags) aren't the user clicking away.
            let synthetic = e.cgEvent?.getIntegerValueField(.eventSourceUserData) == DragGuard.syntheticMarker
            // Where the click happened (a held-back click is delivered after the pointer moved on).
            let at = e.cgEvent.map { CGPoint(x: $0.location.x, y: NSScreen.primaryHeight - $0.location.y) } ?? NSEvent.mouseLocation
            MainActor.assumeIsolated {
                guard let self, !synthetic, !self.menuTracking, !self.model.openRect.contains(at) else { return }
                dlog("close: click outside at \(at) openRect=\(self.model.openRect)")
                self.close()
            }
        }) { monitors.append(g) }
    }

    private func removeMonitors() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
    }

    private var menuTracking = false
    /// The slider being dragged (pressed on, button still down).
    private var activeSlider: NotchModel.Slider?

    private func slider(at p: CGPoint) -> NotchModel.Slider? {
        let wp = windowPoint(p)
        return model.sliders.values.first { $0.frame.insetBy(dx: -4, dy: -6).contains(wp) }
    }

    /// Where `p` (screen) falls along a slider, 0…1.
    private func fraction(of p: CGPoint, in frame: CGRect) -> Double {
        let wp = windowPoint(p)
        return frame.width > 0 ? min(1, max(0, (wp.x - frame.minX) / frame.width)) : 0
    }

    /// Pops a menu up under one of the notch's controls and keeps the notch open while it's up.
    func popUpMenu(_ menu: NSMenu, below controlID: String) {
        guard model.isOpen, let view = panel.contentView, let ctl = model.controls[controlID] else { return }
        let f = ctl.frame // SwiftUI .global = top-left window coords
        let y = view.isFlipped ? f.maxY + 6 : view.bounds.height - f.maxY - 6
        closeTimer?.invalidate()
        closeTimer = nil
        menuTracking = true
        model.pressedControl = nil
        // Blocks until the menu is dismissed.
        menu.popUp(positioning: nil, at: NSPoint(x: f.minX, y: y), in: view)
        menuTracking = false
        model.hoveredControl = nil
        // Re-evaluate where the pointer ended up; close if it left while the menu was open.
        if model.isOpen && !model.openRect.contains(NSEvent.mouseLocation) { close() }
    }

    /// Converts a screen point to the hosting view's top-left coordinate space (SwiftUI `.global`).
    private func windowPoint(_ p: CGPoint) -> CGPoint {
        CGPoint(x: p.x - panel.frame.minX, y: panel.frame.maxY - p.y)
    }

    private func scroll(_ dy: CGFloat, at p: CGPoint) -> Bool {
        let wp = windowPoint(p)
        guard let area = model.scrollAreas.values.first(where: { $0.frame.contains(wp) }) else { return false }
        area.scroll(dy)
        // Rows moved under a still pointer: once their new frames are in, re-check what it's over.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            MainActor.assumeIsolated { self?.pointerMoved() }
        }
        return true
    }

    private func control(at p: CGPoint) -> (String, NotchModel.Control)? {
        let wp = windowPoint(p)
        // Controls can nest (a process row and its × button): the smallest one under the pointer wins.
        return model.controls.filter { $0.value.frame.insetBy(dx: -3, dy: -3).contains(wp) }
            .min { $0.value.frame.width * $0.value.frame.height < $1.value.frame.width * $1.value.frame.height }
            .map { ($0.key, $0.value) }
    }


    private func pointerMoved() {
        guard model.isOpen, !closing, !menuTracking, !isHeld else { return }
        let p = NSEvent.mouseLocation
        if model.openRect.contains(p) {
            sticky = false // the pointer made it in; from now on leaving closes as usual
            closeTimer?.invalidate()
            closeTimer = nil
            let ctl = control(at: p)?.0
            if ctl != model.hoveredControl { model.hoveredControl = ctl }
            let id = ctl == nil ? tile(at: p)?.id : nil
            if id != model.hoveredID { model.hoveredID = id }
        } else if closeTimer == nil && !sticky && !model.isArranging {
            // (While choosing icons the panel stays until Done or a click outside: Tuck's own
            // drags hold the pointer back, and where it lands afterwards shouldn't end the session.)
            if model.hoveredID != nil { model.hoveredID = nil }
            let session = openSession
            closeTimer = Timer.scheduledTimer(withTimeInterval: 0.22, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, session == self.openSession, self.model.isOpen, !self.closing, !self.model.isArranging else { return }
                    self.closeTimer = nil
                    if !self.isHeld, !self.model.openRect.contains(NSEvent.mouseLocation) {
                        dlog("close: pointer left at \(NSEvent.mouseLocation) openRect=\(self.model.openRect)")
                        self.close()
                    }
                }
            }
        }
    }

    private func handleClick(type: NSEvent.EventType, at p: CGPoint, flags: NSEvent.ModifierFlags, window: NSWindow?, synthetic: Bool) -> Bool {
        guard window === panel else { return false }
        // Tuck's own synthetic clicks (overflow toggle, ⌘-drags) aren't the user's.
        if synthetic { return true }
        if type == .leftMouseDown { dlog("panel press at (\(Int(p.x)), \(Int(p.y))) tile=\(tile(at: p)?.displayName ?? "-")") }
        let isDown = type == .leftMouseDown || type == .rightMouseDown
        if type == .leftMouseDown, let s = slider(at: p) {
            activeSlider = s
            s.onChange(fraction(of: p, in: s.frame), false)
            return true
        }
        if type == .leftMouseUp, let s = activeSlider {
            activeSlider = nil
            s.onChange(fraction(of: p, in: s.frame), true)
            return true
        }
        if let (id, ctl) = control(at: p) {
            if isDown { model.pressedControl = id; return true }
            model.pressedControl = nil
            if type == .leftMouseUp { ctl.action() }
            return true
        }
        model.pressedControl = nil
        guard let item = tile(at: p) else { return false }
        if model.isArranging {
            // Choosing icons acts on the press: a quick click's release can land during one of
            // Tuck's own drags, and a release without its press isn't a click. (Nothing opens
            // under the pointer here, so acting on the press is safe.)
            if type == .leftMouseDown { model.onActivate(item, false) }
            return true
        }
        // Opening an icon's menu acts on the release, so the release can't pick an item in the
        // menu that just opened.
        if isDown { return true }
        model.onActivate(item, type == .rightMouseUp || flags.contains(.control))
        return true
    }

    /// Deterministic tile hit-testing that mirrors NotchContent's layout.
    /// A click you made over the open panel while Tuck held your input (PointerHold), handed
    /// straight to the panel's click handling. Returns false if the panel wasn't there, so the
    /// click is reposted where you made it instead. `p` is in AX (top-left) coordinates.
    func handleHeldClick(_ type: CGEventType, at p: CGPoint, flags: CGEventFlags) -> Bool {
        let cocoa = CGPoint(x: p.x, y: NSScreen.primaryHeight - p.y)
        let s = model.openSize, f = model.geometry.screenFrame
        let shape = CGRect(x: f.midX - s.width / 2, y: f.maxY - s.height, width: s.width, height: s.height)
        guard model.isOpen, !closing, panel.isVisible, shape.contains(cocoa),
              let nsType = NSEvent.EventType(rawValue: UInt(type.rawValue)) else { return false }
        _ = handleClick(type: nsType, at: cocoa, flags: NSEvent.ModifierFlags(rawValue: UInt(flags.rawValue)), window: panel, synthetic: false)
        return true // over the panel: the panel takes it, tile or not
    }

    func tile(at p: CGPoint) -> MenuBarItem? {
        guard model.showsGrid else { return nil }
        let size = model.openSize, f = model.geometry.screenFrame
        let top = f.maxY - model.geometry.notchSize.height - 6
        let cols = model.columns
        let gridW = CGFloat(cols) * NotchModel.tile.width + CGFloat(cols - 1) * NotchModel.spacing
        let left = f.midX - gridW / 2
        let step = CGSize(width: NotchModel.tile.width + NotchModel.spacing, height: NotchModel.tile.height + NotchModel.spacing)
        let dx = p.x - left, dy = top - p.y
        guard dx >= 0, dy >= 0, size.width > 0 else { return nil }
        let c = Int(dx / step.width), r = Int(dy / step.height)
        guard c < cols, dx - CGFloat(c) * step.width <= NotchModel.tile.width,
              dy - CGFloat(r) * step.height <= NotchModel.tile.height else { return nil }
        let i = r * cols + c
        return i < model.items.count ? model.items[i] : nil
    }
}
