import AppKit

/// Tuck's menu bar icon, which doubles as the divider.
///
/// Every icon left of it is tucked into the notch. It does that by widening itself (glyph drawn
/// at its right end, blank to the left) until macOS has no room left for the icons on its left
/// and hides them.
///
/// The width is computed from MenuBarAgent's layout rule (docs/macos27-menubar.md §3): an entry
/// may start no further left than 20 pt right of the notch, macOS hides the leftmost icons first,
/// a hidden icon adds the 16-pt « (8 pt from the first visible icon), and a slot is the item's
/// length + 16. The bar is right-anchored, so our right edge doesn't depend on our width: the
/// result doesn't depend on our current width either, which is what keeps it from oscillating.
/// It's re-fitted whenever our window reports a move made by someone else, i.e. whenever an icon
/// to our right changes width, appears or disappears, and when the front app's menus change the
/// room available. No polling.
@MainActor
final class StatusIcon: NSObject {
    static let natural: CGFloat = 24
    /// Space deliberately left unfilled. Every menu bar slot is ≥ 20 pt wide, so nothing fits in it.
    private static let margin: CGFloat = 4

    let item: NSStatusItem
    var onClick: ((NSEvent?) -> Void)?
    /// Called (debounced by the owner) when macOS moved or resized our slot.
    var onMoved: (() -> Void)?
    /// Called on every frame change, including our own resizes.
    var onFrameChange: (() -> Void)?

    var isArranging = false { didSet { render() } }

    private var fitGeneration = 0
    private(set) var isFitting = false
    private var lastOwnChange = Date.distantPast
    private var recheck: DispatchWorkItem?

    override init() {
        // Leftovers from older builds. The position seed in particular is used by macOS whenever
        // it has no stored position for our icon, silently re-placing it.
        for key in ["NSStatusItem Preferred Position tuck.main", "NSStatusItem Preferred Position tuck.divider", "tuck.visibleBoundary"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        // Start at the last fitted width, so the icons that were hidden stay hidden from the very
        // first frame (a fresh fit corrects it if the bar changed meanwhile).
        let saved = UserDefaults.standard.object(forKey: "tuck.lastLength") as? CGFloat
        item = NSStatusBar.system.statusItem(withLength: max(Self.natural, min(saved ?? Self.natural, 1200)))
        item.autosaveName = "tuck.main"
        item.behavior = []
        super.init()
        if let b = item.button {
            b.target = self
            b.action = #selector(clicked)
            b.sendAction(on: [.leftMouseUp, .rightMouseUp])
            b.imagePosition = .imageOnly
            b.imageScaling = .scaleNone
            b.setAccessibilityLabel("Tuck")
            b.toolTip = "Tuck — icons left of this one live in the notch"
        }
        render()
        MenuBarScanner.ownFrameHint = frameAX
        if let w = item.button?.window {
            for n in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
                NotificationCenter.default.addObserver(forName: n, object: w, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        MenuBarScanner.ownFrameHint = self.frameAX
                        self.onFrameChange?()
                        guard !self.isFitting, Date().timeIntervalSince(self.lastOwnChange) > 0.4 else {
                            // Probably our own resize, but something else may have moved us at the
                            // same moment: look again once things have settled (a no-op if not).
                            self.recheck?.cancel()
                            let work = DispatchWorkItem { [weak self] in
                                MainActor.assumeIsolated {
                                    guard let self, !self.isFitting else { return }
                                    self.onMoved?()
                                }
                            }
                            self.recheck = work
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
                            return
                        }
                        self.onMoved?()
                    }
                }
            }
        }
    }

    @objc private func clicked() { onClick?(NSApp.currentEvent) }

    /// Glyph drawn flush right inside whatever width we occupy.
    private func render() {
        let width = max(Self.natural, item.length) - 4 // the button keeps a little inset
        let symbol = NSImage(systemSymbolName: "rectangle.topthird.inset.filled",
                             accessibilityDescription: "Tuck")?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .semibold))
        let img = NSImage(size: NSSize(width: width, height: 18), flipped: false) { rect in
            guard let symbol else { return true }
            let s = symbol.size
            symbol.draw(in: NSRect(x: rect.maxX - s.width - (Self.natural - 4 - s.width) / 2, y: (rect.height - s.height) / 2,
                                   width: s.width, height: s.height))
            return true
        }
        img.isTemplate = true
        item.button?.image = img
    }

    var isWide: Bool { item.length > Self.natural + 0.5 }

    /// Our slot in AX (top-left) coordinates.
    var frameAX: CGRect? {
        guard let w = item.button?.window, w.frame.width > 0 else { return nil }
        return NSScreen.toAX(w.frame)
    }

    private func setLength(_ length: CGFloat) {
        guard abs(item.length - length) > 0.5 else { return }
        lastOwnChange = Date()
        item.length = length
        render()
    }

    /// Back to natural width (cancels any fit in progress).
    func reveal() {
        fitGeneration += 1
        setLength(Self.natural)
    }

    /// Frees `width` points on our left (e.g. to make room for an icon about to move right of us).
    func shrink(by width: CGFloat) {
        fitGeneration += 1
        setLength(max(Self.natural, item.length - width))
    }


    // MARK: Fitting

    /// MenuBarAgent's layout constants on macOS 27 (reverse-engineered, verified on device).
    private enum MBA {
        /// A visible entry must start ≥ 20 pt right of the notch (and of the front app's menus).
        static let edgeMargin: CGFloat = 20
        /// The « (16 pt) plus its gap to the first visible icon (8 pt), present once anything is hidden.
        static let chevron: CGFloat = 24
        /// Slot width = status item length + 16.
        static let slotPadding: CGFloat = 16
        /// Gap around an icon macOS never hides (the camera/mic indicator).
        static let unhideableGap: CGFloat = 14
    }

    /// Our right-hand neighbour when we last fitted, to find our place again if macOS hid us (a
    /// hidden slot is stacked under the «, not where it belongs).
    private var anchor: (owner: String, gap: CGFloat)?
    /// Correction learned when the computed width turned out wrong (something the model doesn't
    /// cover sits left of us). Normally 0.
    private var correction: CGFloat = 0
    /// The bar `correction` was learned on, as Tuck sees it (see `context`). When it differs, the
    /// correction is dropped: it was learned for another bar. (On 2026-11-06 a Live Activity pill
    /// hid the divider before it showed up in the accessibility tree; the fit stepped the
    /// correction to its −64 limit, and once the pill showed up, that −64 left the divider 64 pt
    /// short, with every later fit refusing to run.)
    private var correctionContext: [String]?
    /// The bar start the last fit used; a front-app switch only matters if it changes this.
    private(set) var fittedStart: CGFloat?
    private let ownKey = "pid:\(ProcessInfo.processInfo.processIdentifier)"

    /// Leftmost x where a visible entry may start: 20 pt right of the notch, or of the front app's
    /// menus if there are so many that they continue right of the notch. (AX coordinates.)
    nonisolated static func barStart(notch: CGRect) -> CGFloat {
        var start = notch.maxX
        if let front = NSWorkspace.shared.frontmostApplication,
           let bar = AX.element(AX.app(front.processIdentifier), kAXMenuBarAttribute as String) {
            for menu in AX.children(bar) {
                let f = AX.frame(menu)
                if f.width > 0, f.minX >= notch.maxX - 1 { start = max(start, f.maxX) }
            }
        }
        return start + MBA.edgeMargin
    }

    private struct State {
        var own: CGRect
        var layout: MenuBarScanner.Layout
        var start: CGFloat
    }

    /// Our frame plus the layout, read until two consecutive reads agree (mid-re-layout reads differ).
    private func settledState(notch: CGRect) async -> State? {
        var last: State?
        for _ in 0..<8 {
            let (layout, start) = await Task.detached { (MenuBarScanner.currentLayout(), Self.barStart(notch: notch)) }.value
            guard let layout, let own = frameAX else { return nil }
            let state = State(own: own, layout: layout, start: start)
            if let l = last, l.own == own, l.layout.chevron == layout.chevron, l.layout.slots == layout.slots { return state }
            last = state
            // Only MenuBarAgent's own data is read here (no lagging app frames): a short wait
            // is enough to tell a finished re-layout from one in progress.
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return last
    }

    /// What the fit rule depends on outside Tuck's own width: the bar start, every icon drawn
    /// right of us (owner and width), and every icon macOS never hides (e.g. a Live Activity
    /// pill). Our own width doesn't change it (icons left of us are hidden or stacked).
    private func context(_ s: State, notch: CGRect) -> [String] {
        var c = ["start \(Int(s.start.rounded()))"]
        for (slot, owner) in zip(s.layout.slots, s.layout.owners) where owner != ownKey && !owner.isEmpty {
            let drawnRight = slot.minX >= s.own.maxX - 1 && !MenuBarScanner.isStacked(slot, notch: notch, chevron: s.layout.chevron)
            if drawnRight || isUnhideable(slot, s.layout) { c.append("\(owner) \(Int(slot.width.rounded()))") }
        }
        return c.sorted()
    }

    private func isUnhideable(_ slot: CGRect, _ layout: MenuBarScanner.Layout) -> Bool {
        layout.unhideable.contains { abs($0.midX - slot.midX) < 2 }
    }

    /// Other icons that are visible left of us (and should be hidden).
    private func showingOnLeft(_ s: State, notch: CGRect) -> [CGRect] {
        zip(s.layout.slots, s.layout.owners).filter { slot, owner in
            owner != ownKey && !owner.isEmpty && slot.maxX <= s.own.minX + 1
                && !MenuBarScanner.isStacked(slot, notch: notch, chevron: s.layout.chevron) && !isUnhideable(slot, s.layout)
        }.map(\.0)
    }

    /// The length that hides every icon on our left, keeping slack for icons on our right that
    /// change width. Depends only on things our own width doesn't change. nil if macOS has hidden
    /// us and we can't tell where we belong.
    private func target(_ s: State, notch: CGRect) -> (length: CGFloat, slack: CGFloat)? {
        let stacked = MenuBarScanner.isStacked(s.own, notch: notch, chevron: s.layout.chevron)
        let others = zip(s.layout.slots, s.layout.owners).filter { $0.1 != ownKey && !$0.1.isEmpty }
        // Our right edge: the bar is right-anchored, so it stays put while we resize.
        let right: CGFloat
        if !stacked {
            right = s.own.maxX
        } else {
            guard let a = anchor,
                  let x = others.filter({ $0.1 == a.owner && !MenuBarScanner.isStacked($0.0, notch: notch, chevron: s.layout.chevron) })
                    .map(\.0.minX).min()
            else { return nil }
            right = x - a.gap
        }
        let ownMinX = right - s.own.width
        // Icons on our left in macOS's order: visible there now, or hidden. (Our width doesn't
        // change which icons these are, only whether they're shown.)
        let tucked = others.filter { slot, _ in
            !isUnhideable(slot, s.layout)
                && (MenuBarScanner.isStacked(slot, notch: notch, chevron: s.layout.chevron) || slot.maxX <= ownMinX + 1)
        }.map(\.0.width)
        // Icons macOS never hides that sit on our left keep their room.
        let fixed = others.filter { slot, _ in isUnhideable(slot, s.layout) && slot.maxX <= ownMinX + 1 }
            .reduce(0) { $0 + $1.0.width + MBA.unhideableGap }
        // Widest slot that stays visible with everything on our left hidden (the « included).
        let maxSlot = right - (s.start + MBA.chevron + fixed)
        // Slack: our right-hand icons may grow by this much without macOS hiding us, and shrink
        // by this much without the last hidden icon fitting again. The last hidden icon could be
        // any of them (hidden slots are stacked), so use the smallest. If it's the only hidden
        // one, the « disappears along with it, which makes 24 pt more room.
        let smallest = tucked.min() ?? 40
        var slack = min(16, ((smallest - 2) / 2).rounded(.down))
        if tucked.count == 1 { slack = min(slack, ((smallest - MBA.chevron - 2) / 2).rounded(.down)) }
        slack = max(0, slack)
        let extra = s.own.width - item.length // = MBA.slotPadding
        let length = (maxSlot - slack - (extra > 0 ? extra : MBA.slotPadding) + correction).rounded(.down)
        return (max(Self.natural, length), slack)
    }

    private func rememberAnchor(_ s: State, notch: CGRect) {
        let right = zip(s.layout.slots, s.layout.owners).filter {
            $0.1 != ownKey && !$0.1.isEmpty && $0.0.minX >= s.own.maxX - 1
                && !MenuBarScanner.isStacked($0.0, notch: notch, chevron: s.layout.chevron)
        }.min { $0.0.minX < $1.0.minX }
        anchor = right.map { (owner: $0.1, gap: $0.0.minX - s.own.maxX) }
        fittedStart = s.start
    }

    enum FitResult { case fitted, misplaced, cancelled, failed }

    /// Sets the width that hides every icon on our left (see `target`).
    /// - Parameter notch: the notch rect in AX coordinates.
    func fit(notch: CGRect) async -> FitResult {
        let result = await fitOnce(notch: notch)
        if result == .fitted { UserDefaults.standard.set(item.length, forKey: "tuck.lastLength") }
        return result
    }

    private func fitOnce(notch: CGRect) async -> FitResult {
        if MenuBarScanner.menuBarAgentPID == nil { return await legacyFit(notch: notch) }
        fitGeneration += 1
        let gen = fitGeneration
        isFitting = true
        defer { isFitting = false; lastOwnChange = Date() }

        var lastComputed: CGFloat? // the length this fit last set from the rule
        var lastStart: CGFloat?    // the bar start it was computed for
        var lastRightX: CGFloat?   // where the first visible icon on our right started
        for _ in 0..<8 {
            guard gen == fitGeneration else { return .cancelled }
            // Never resize under a drag in progress; the owner retries after the button is released.
            guard NSEvent.pressedMouseButtons == 0 else { return .cancelled }
            guard let s = await settledState(notch: notch) else { return .failed }
            guard gen == fitGeneration else { return .cancelled }
            let ctx = context(s, notch: notch)
            if ctx != correctionContext {
                if correction != 0 { dlog("fit: the bar changed → correction \(Int(correction)) dropped") }
                correction = 0
                correctionContext = ctx
            }

            let length = item.length
            let stacked = MenuBarScanner.isStacked(s.own, notch: notch, chevron: s.layout.chevron)
            let ok = !stacked && showingOnLeft(s, notch: notch).isEmpty
            guard var t = target(s, notch: notch) else {
                // Hidden right after we set a computed width: the rule was off for this bar (e.g. a
                // wider « than ours). Step down and remember it, rather than going back to natural
                // width and computing the same thing again forever.
                let rightNow = s.layout.slots.filter { !MenuBarScanner.isStacked($0, notch: notch, chevron: s.layout.chevron) && $0.minX >= (lastRightX ?? .infinity) - 1 }.map(\.minX).min()
                if let last = lastComputed, abs(length - last) < 1, abs(correction) < 64,
                   let start = lastStart, abs(start - s.start) < 0.5,          // the bar start didn't move
                   let rx = lastRightX, let now = rightNow, abs(now - rx) < 0.5 { // nor did our right neighbour
                    correction -= 8
                    dlog("fit: hidden at the computed \(Int(length)) → correction \(Int(correction))")
                    setLength(max(Self.natural, length - 8))
                    lastComputed = item.length
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    continue
                }
                // Hidden, and no idea where we belong: back to natural width, then compute from there.
                if length <= Self.natural + 0.5 { return .misplaced }
                dlog("fit: hidden with no anchor → natural width")
                setLength(Self.natural)
                try? await Task.sleep(nanoseconds: 150_000_000)
                continue
            }
            if abs(t.length - length) < 1 {
                if ok {
                    rememberAnchor(s, notch: notch)
                    dlog("fit: \(Int(length)) (slot \(Int(s.own.minX))+\(Int(s.own.width)), start \(Int(s.start)), slack \(Int(t.slack)), correction \(Int(correction)))")
                    return .fitted
                }
                if stacked && length <= Self.natural + 0.5 { return .misplaced }
                // The rule predicted this width, but macOS laid it out differently (something
                // the model doesn't cover sits left of us). Step toward the right side and keep
                // the correction; only ever moves one way per fit, so it can't oscillate.
                // Never past ±64 pt, but always back toward the rule: a correction learned for a bar
                // that has changed since (unseen, e.g. a Live Activity that came and went before
                // it showed up in the accessibility tree) must be able to unwind.
                let step: CGFloat = stacked ? -8 : 8
                guard abs(correction) < 64 || abs(correction + step) < abs(correction) else { return .failed }
                correction += step
                t.length = max(Self.natural, t.length + step)
                dlog("fit: model off at \(Int(length)) (\(stacked ? "we're hidden" : "icons showing on our left")) → correction \(Int(correction))")
            } else {
                dlog("fit: \(Int(length)) → \(Int(t.length)) (\(stacked ? "hidden" : ok ? "outside change" : "icons showing on our left"))")
            }
            setLength(t.length)
            lastComputed = t.length
            lastStart = s.start
            lastRightX = s.layout.slots.filter { !MenuBarScanner.isStacked($0, notch: notch, chevron: s.layout.chevron) && $0.minX >= s.own.maxX - 1 }.map(\.minX).min()
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        return .failed
    }


    // MARK: Fitting without MenuBarAgent (macOS 26 and earlier)

    /// Correction for `legacyFit`, learned per bar start: negative when macOS dropped us at the
    /// computed width, positive when icons still showed on our left.
    private var legacyCorrection: CGFloat = 0
    private var legacyCorrectionStart: CGFloat?

    /// Before macOS 27 there's no MenuBarAgent layout to read and no «: status items that don't fit
    /// between the notch (or the front app's menus) and the right edge just aren't drawn. So the
    /// divider takes the room right up to the bar start, and nothing fits on its left. The bar is
    /// right-anchored, so our right edge stays put while we resize and fixes the width. Checked by
    /// measurement, not by a model of the layout: if macOS drops us, step down; if an icon still
    /// shows on our left, step up.
    private func legacyFit(notch: CGRect) async -> FitResult {
        fitGeneration += 1
        let gen = fitGeneration
        isFitting = true
        defer { isFitting = false; lastOwnChange = Date() }
        for _ in 0..<8 {
            guard gen == fitGeneration else { return .cancelled }
            guard NSEvent.pressedMouseButtons == 0 else { return .cancelled }
            let start = await Task.detached { Self.barStart(notch: notch) }.value
            guard gen == fitGeneration else { return .cancelled }
            if let learned = legacyCorrectionStart, abs(learned - start) > 0.5 { legacyCorrection = 0 }
            legacyCorrectionStart = start
            guard let own = frameAX else { return .failed }
            let length = item.length
            if !isDrawn(notch: notch) {
                // Dropped at this width: step down (and remember), or give up at natural width.
                if length <= Self.natural + 0.5 { dlog("fit (no MenuBarAgent): not drawn at natural width"); return .failed }
                if legacyCorrection > -64 { legacyCorrection -= 8 }
                dlog("fit (no MenuBarAgent): dropped at \(Int(length)) → correction \(Int(legacyCorrection))")
                setLength(max(Self.natural, length - 8))
                try? await Task.sleep(nanoseconds: 200_000_000)
                continue
            }
            let extra = max(0, own.width - length) // any padding macOS puts around the button
            let target = max(Self.natural, (own.maxX - start - extra + legacyCorrection).rounded(.down))
            if abs(target - length) < 1 {
                let showing = await Task.detached { Self.iconShowing(from: notch.maxX, to: own.minX, y: own.midY) }.value
                if showing, legacyCorrection < 64 {
                    legacyCorrection += 8
                    dlog("fit (no MenuBarAgent): an icon shows on our left at \(Int(length)) → correction \(Int(legacyCorrection))")
                    setLength(length + 8)
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    continue
                }
                fittedStart = start
                dlog("fit (no MenuBarAgent): \(Int(length)) (\(Int(own.minX))+\(Int(own.width)), start \(Int(start)), correction \(Int(legacyCorrection)))")
                return .fitted
            }
            dlog("fit (no MenuBarAgent): \(Int(length)) → \(Int(target))")
            setLength(target)
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return .failed
    }

    /// Whether macOS draws our icon right now (pre-27: one that doesn't fit is taken off screen or
    /// left over the notch).
    private func isDrawn(notch: CGRect) -> Bool {
        guard let w = item.button?.window, w.isVisible, w.occlusionState.contains(.visible), let f = frameAX else { return false }
        let onScreen = NSScreen.screens.contains { NSScreen.toAX($0.frame).insetBy(dx: -1, dy: -1).contains(f) }
        return onScreen && f.minX >= notch.maxX - 1
    }

    /// Is another app's status icon drawn between `minX` and `maxX` (AX)? Hit-tests every 6 pt;
    /// status icons are AXMenuExtra elements (the front app's own menus aren't).
    nonisolated static func iconShowing(from minX: CGFloat, to maxX: CGFloat, y: CGFloat) -> Bool {
        let me = ProcessInfo.processInfo.processIdentifier
        var x = minX + 3
        while x < maxX - 3 {
            if let hit = AX.hitTest(CGPoint(x: x, y: y)), AX.pid(hit) != me {
                var e: AXUIElement? = hit
                for _ in 0..<3 {
                    guard let c = e else { break }
                    if AX.string(c, kAXSubroleAttribute) == "AXMenuExtra" { return true }
                    e = AX.element(c, kAXParentAttribute)
                }
            }
            x += 6
        }
        return false
    }
}
