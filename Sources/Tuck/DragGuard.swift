import AppKit

/// Works around a macOS 27.0.1 MenuBarAgent crash: ⌘-dragging the "Audio and Video Controls"
/// icon (the camera/mic privacy indicator) trips an assertion in MenuBarAgent, which crashes and
/// takes every menu bar icon with it for several seconds. Reproduced with and without Tuck.
///
/// This event tap swallows a ⌘-drag that starts on such an icon, so MenuBarAgent never sees it.
/// Only left-mouse down/drag/up events pass through the tap.
@MainActor
final class DragGuard {
    /// Marks Tuck's own synthetic events so they're never touched.
    nonisolated static let syntheticMarker: Int64 = 0x7475_636B // "tuck"

    /// System icons that crash MenuBarAgent when ⌘-dragged.
    nonisolated static let unmovableIdentifiers: Set<String> = ["com.apple.menuextra.audiovideo"]

    /// Frames (AX coords) of icons that must not be ⌘-dragged right now.
    var unmovableFrames: () -> [CGRect] = { [] }
    /// The menu bar band (AX coords): clicks elsewhere are ignored without any work.
    var menuBar: () -> CGRect = { .zero }
    /// The user started ⌘-dragging something in the menu bar at this point (AX coords).
    var onUserDragStart: (CGPoint) -> Void = { _ in }
    /// The user's ⌘-drag in the menu bar ended (button released).
    var onUserDragEnd: () -> Void = {}
    /// Before a ⌘-drag in the menu bar reaches macOS: should the divider first shrink to its small
    /// size? Returns the point the press should land on afterwards, or nil to leave things as they are.
    var pressPointAfterShrinking: (CGPoint) -> CGPoint? = { _ in nil }
    /// Shrinks the divider and calls back once the bar has re-laid out.
    var shrink: (@escaping () -> Void) -> Void = { $0() }

    fileprivate var swallowing = false
    fileprivate var userDragging = false
    // A ⌘-press held back while the divider shrinks, plus what the user did meanwhile.
    fileprivate var deferredDown: CGEvent?
    fileprivate var deferredDrag: CGEvent?
    fileprivate var deferredUp: CGEvent?

    /// Delivers the held-back press (and the latest drag / the release, if any) to macOS.
    private func releaseDeferred() {
        guard let down = deferredDown else { return }
        deferredDown = nil
        for e in [down, deferredDrag, deferredUp].compactMap({ $0 }) {
            e.setIntegerValueField(.eventSourceUserData, value: PointerHold.replayMarker)
            e.post(tap: .cghidEventTap)
            usleep(8_000)
        }
        deferredDrag = nil
        if deferredUp != nil { deferredUp = nil; userDragging = false; onUserDragEnd() }
    }
    fileprivate var tap: CFMachPort?

    func start() {
        guard tap == nil else { return }
        let mask = (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.leftMouseDragged.rawValue)
            | (1 << CGEventType.leftMouseUp.rawValue)
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: CGEventMask(mask), callback: dragGuardCallback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque())
        else { dlog("drag guard: couldn't create event tap"); return }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    /// Returns nil to drop the event.
    fileprivate func handle(_ type: CGEventType, _ event: CGEvent) -> CGEvent? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return event
        }
        let marker = event.getIntegerValueField(.eventSourceUserData)
        if marker == Self.syntheticMarker || marker == PointerHold.replayMarker { return event }
        switch type {
        case .leftMouseDown:
            swallowing = false
            let p = event.location
            if event.flags.contains(.maskCommand), menuBar().contains(p),
               unmovableFrames().contains(where: { $0.insetBy(dx: -3, dy: -3).contains(p) }) {
                swallowing = true
                dlog("drag guard: blocked ⌘-drag of an unmovable system icon at \(p)")
                NSSound.beep()
                return nil
            }
            if event.flags.contains(.maskCommand), menuBar().contains(p) {
                onUserDragStart(p)
                userDragging = true
                // A press on the wide divider: narrow it first so macOS can drag it; the press
                // reaches macOS once the bar has re-laid out. (Other presses pass straight through.)
                if let q = pressPointAfterShrinking(p), let copy = event.copy() {
                    copy.location = q
                    deferredDown = copy
                    shrink { [weak self] in self?.releaseDeferred() }
                    return nil
                }
            }
        case .leftMouseDragged:
            if swallowing { return nil }
            if deferredDown != nil { deferredDrag = event.copy(); return nil }
        case .leftMouseUp:
            if swallowing { swallowing = false; return nil }
            if deferredDown != nil { deferredUp = event.copy(); return nil }
            if userDragging { userDragging = false; onUserDragEnd() }
        default:
            break
        }
        return event
    }
}

private func dragGuardCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let guardObj = Unmanaged<DragGuard>.fromOpaque(refcon).takeUnretainedValue()
    let out = MainActor.assumeIsolated { guardObj.handle(type, event) }
    return out.map { Unmanaged.passUnretained($0) }
}

/// While Tuck performs one of its own pointer actions (a ⌘-drag, ~0.4 s, or a click on macOS's «
/// button), real pointer input would fight it: a real move or click can drop the icon somewhere
/// else, and the action's final "put the cursor back" would undo whatever the user moved meanwhile.
/// So for the duration, real pointer events are held back. Afterwards the cursor is placed where
/// the user's own motion took it, and their clicks are delivered (as exact copies, in order).
/// The tap only exists during the action (no idle cost) and runs on its own thread.
final class PointerHold: @unchecked Sendable {
    static let shared = PointerHold()
    /// Marks replayed user clicks: they're the user's (the panel handles them), not Tuck's own.
    static let replayMarker: Int64 = 0x7265_706C // "repl"
    /// Marks end()'s fence events: base + sequence number.
    static let fenceMarker: Int64 = 0x6665_6E00_0000 // "fen"
    /// A held click made over Tuck's open panel, handed straight to the panel (AX point). Returns
    /// whether the click belonged to the panel. Set once by the app; called on the main thread.
    @MainActor var panelClick: ((CGEventType, CGPoint, CGEventFlags) -> Bool)?
    private var fenceSent: Int64 = 0
    private var fenceSeen: Int64 = 0
    private let lock = NSLock()
    private var delta = CGVector.zero
    private var held = 0
    private var clicks: [(event: CGEvent, at: CGVector)] = []
    private var passing = false   // draining: let everything through from now on
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var original: CGPoint?

    @MainActor func begin() {
        end()
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged,
                                    .rightMouseDown, .rightMouseUp, .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << CGEventMask($1.rawValue)) }
        // At the HID level, so held-back motion doesn't move the cursor during the action either.
        guard let tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: mask, callback: pointerHoldCallback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return }
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        lock.withLock {
            delta = .zero; held = 0; clicks = []; passing = false
            self.tap = tap; self.source = source
            original = CGEvent(source: nil)?.location
        }
        CFRunLoopAddSource(Self.runLoop, source, .commonModes)
        CFRunLoopWakeUp(Self.runLoop)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    /// Ends the hold. Your held-back clicks are delivered in order: those made over Tuck's open
    /// panel straight to the panel (so they can't depend on macOS having applied "take clicks
    /// again" yet), the rest reposted where you made them. Then a fence event goes through the
    /// same stream: once the tap sees it, everything you did before it has been accounted for
    /// (no timing guess), and it also puts the pointer where your own motion took it, after any
    /// reposted click. Only when a fence comes back with nothing new held does the hold let go.
    @MainActor func end() {
        guard let (tap, source, original) = lock.withLock({ () -> (CFMachPort, CFRunLoopSource?, CGPoint?)? in
            guard let tap = self.tap else { return nil }
            self.tap = nil // from here on, a "tap disabled" event must not re-enable it
            return (tap, self.source, self.original)
        }) else { return }
        let bounds = NSScreen.screens.map { NSScreen.toAX($0.frame) }.reduce(CGRect.null) { $0.union($1) }
        let start = original ?? CGEvent(source: nil)?.location ?? .zero
        func at(_ v: CGVector) -> CGPoint {
            CGPoint(x: min(max(start.x + v.dx, bounds.minX), bounds.maxX - 1), y: min(max(start.y + v.dy, bounds.minY), bounds.maxY - 1))
        }
        var delivered = 0, reposted = 0, toPanel = 0, fenceTimeouts = 0
        var repostedSinceFence = false // reposted clicks still on their way through macOS
        var panelButtons = Set<Int64>() // buttons whose press went to the panel: their release does too
        var releasesKnown = Set<Int64>() // buttons whose press was held in this hold
        while true {
            let (batch, d, heldSoFar) = lock.withLock { () -> ([(event: CGEvent, at: CGVector)], CGVector, Int) in
                let batch = Array(clicks[delivered...])
                delivered = clicks.count
                return (batch, delta, held)
            }
            for c in batch {
                let p = at(c.at)
                let type = c.event.type
                let button = c.event.getIntegerValueField(.mouseEventButtonNumber)
                let isPress = type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown
                // Clicks reposted just before are still on their way through macOS: let them
                // arrive before handing the next click to the panel, so the order is kept.
                func flushReposted() {
                    if repostedSinceFence {
                        if !postFenceAndWait(at: p) { fenceTimeouts += 1 }
                        repostedSinceFence = false
                    }
                }
                var mine: Bool
                if isPress || !releasesKnown.contains(button) {
                    // A press, or a release whose press came before the hold: by where it was made.
                    flushReposted()
                    mine = panelClick?(type, p, c.event.flags) ?? false
                    if isPress {
                        releasesKnown.insert(button)
                        if mine { panelButtons.insert(button) } else { panelButtons.remove(button) }
                    }
                } else {
                    mine = panelButtons.remove(button) != nil
                    if mine { flushReposted(); _ = panelClick?(type, p, c.event.flags) }
                }
                if mine { toPanel += 1; continue }
                // Spaced like a real click: a down and up posted at the same instant get dropped.
                if reposted > 0 { usleep(15_000) }
                c.event.location = p
                c.event.setIntegerValueField(.eventSourceUserData, value: Self.replayMarker)
                c.event.post(tap: .cghidEventTap)
                reposted += 1
                repostedSinceFence = true
            }
            if !postFenceAndWait(at: at(d)) { fenceTimeouts += 1 }
            repostedSinceFence = false
            // Let go only if nothing at all — no click and no motion — was held since this batch:
            // otherwise the pointer would end short of where you moved it.
            let done = lock.withLock { () -> Bool in
                guard clicks.count == delivered, held == heldSoFar else { return false }
                passing = true
                return true
            }
            if done { break }
        }
        let n = lock.withLock { held }
        if n > 0 {
            let d = lock.withLock { delta }
            dlog("pointer hold: held back \(n) events, moved (\(Int(d.dx)), \(Int(d.dy))), \(toPanel) click event(s) to the panel, \(reposted) reposted\(fenceTimeouts > 0 ? ", \(fenceTimeouts) fence timeout(s)" : "")")
        }
        lock.withLock { clicks = []; self.source = nil }
        CGEvent.tapEnable(tap: tap, enable: false)
        CFMachPortInvalidate(tap)
        if let source { CFRunLoopRemoveSource(Self.runLoop, source, .commonModes) }
    }

    /// Posts a marked pointer move to `p` through the HID stream and waits (≤ 250 ms) until the
    /// hold's tap has seen it: events are processed in order, so every event that came before it
    /// has reached the tap by then. Returns false on timeout (e.g. macOS disabled the tap).
    @MainActor private func postFenceAndWait(at p: CGPoint) -> Bool {
        let k = lock.withLock { () -> Int64 in fenceSent += 1; return fenceSent }
        guard let e = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left) else { return false }
        e.setIntegerValueField(.eventSourceUserData, value: Self.fenceMarker + k)
        e.post(tap: .cghidEventTap)
        let deadline = Date().addingTimeInterval(0.25)
        while Date() < deadline {
            if lock.withLock({ fenceSeen >= k }) { return true }
            usleep(300)
        }
        return false
    }

    /// The tap runs on its own thread: if it ran on the main thread, a busy moment there (the
    /// panel redrawing) would make macOS disable the tap and let events slip past it.
    private static let runLoop: CFRunLoop = {
        let ready = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var loop: CFRunLoop?
        let thread = Thread {
            loop = CFRunLoopGetCurrent()
            // Keep the run loop alive while it has no event source.
            let keepAlive = CFRunLoopTimerCreateWithHandler(nil, .greatestFiniteMagnitude, 0, 0, 0) { _ in }
            CFRunLoopAddTimer(CFRunLoopGetCurrent(), keepAlive, .commonModes)
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "tuck.pointer-hold"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        return loop!
    }()

    fileprivate func handle(_ type: CGEventType, _ event: CGEvent) -> CGEvent? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // Re-enable only while the hold is still on (end() clears `tap` before disabling it).
            if let tap = lock.withLock({ self.tap }) {
                dlog("pointer hold: tap was disabled (\(type.rawValue)); re-enabling")
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return event
        }
        let marker = event.getIntegerValueField(.eventSourceUserData)
        if marker > Self.fenceMarker, marker < Self.fenceMarker + 0x1_0000_0000 {
            lock.withLock { fenceSeen = max(fenceSeen, marker - Self.fenceMarker) }
            return event
        }
        if marker == DragGuard.syntheticMarker || marker == Self.replayMarker { return event }
        return lock.withLock {
            if passing { return event }
            delta.dx += event.getDoubleValueField(.mouseEventDeltaX)
            delta.dy += event.getDoubleValueField(.mouseEventDeltaY)
            held += 1
            if type != .mouseMoved, type != .leftMouseDragged, type != .rightMouseDragged, type != .otherMouseDragged,
               let copy = event.copy() {
                clicks.append((copy, delta))
            }
            return nil
        }
    }
}

private func pointerHoldCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let hold = Unmanaged<PointerHold>.fromOpaque(refcon).takeUnretainedValue()
    return hold.handle(type, event).map { Unmanaged.passUnretained($0) }
}
