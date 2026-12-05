import AppKit
import ApplicationServices

/// A single status item ("menu extra") owned by some app.
struct MenuBarItem: Identifiable, Hashable, @unchecked Sendable {
    /// Stable identity across launches: bundle id + AX identifier (or ordinal within the app).
    let id: String
    let pid: pid_t
    let bundleID: String?
    let appName: String
    let detail: String?
    let axIdentifier: String?
    /// Last known frame in AX coordinates. Stale for items the system has dropped from the bar.
    let frame: CGRect
    let element: AXUIElement
    /// Whether the item is actually drawn in the menu bar right now (hit-tested).
    var isVisible: Bool
    /// The item's tooltip (AXHelp). Stats puts its module there ("CPU: Mini").
    var help: String? = nil
    /// A built-in item macOS doesn't let you move or hide (Clock, Control Center, the camera/mic
    /// indicator). Movable built-ins carry MenuBarAgent's "Remove from Menu Bar" custom action;
    /// fixed ones have no custom action at all.
    var isFixed = false
    /// A system reading Tuck shows itself (see SystemStats): set only on Tuck's own built-in
    /// tiles, which aren't menu bar icons at all.
    var stat: StatKind? = nil
    /// One of the Stats app's CPU / RAM / GPU / Sensors icons, which Tuck's built-in tiles replace.
    var isReplacedByBuiltIn: Bool { bundleID == StatKind.statsBundleID && help.flatMap(StatKind.init(statsHelp:)) != nil }

    /// Tuck's own tile for a system reading.
    static func builtIn(_ kind: StatKind) -> MenuBarItem {
        let pid = ProcessInfo.processInfo.processIdentifier
        var item = MenuBarItem(id: kind.itemID, pid: pid, bundleID: Bundle.main.bundleIdentifier, appName: kind.title, detail: nil,
                               axIdentifier: nil, frame: .zero, element: AXUIElementCreateApplication(pid), isVisible: false)
        item.stat = kind
        return item
    }

    var displayName: String {
        if let detail, detail.caseInsensitiveCompare(appName) != .orderedSame {
            return "\(appName) · \(detail)"
        }
        return appName
    }

    static func == (a: MenuBarItem, b: MenuBarItem) -> Bool { a.id == b.id && a.isVisible == b.isVisible && a.frame == b.frame }
    func hash(into h: inout Hasher) { h.combine(id) }
}

struct RunningAppInfo: Sendable {
    let pid: pid_t
    let bundleID: String?
    let name: String
}

/// Remembers which processes have menu bar extras, so a normal scan only talks to the
/// handful that do (plus any process we haven't seen yet) instead of every running process.
final class ExtrasDirectory: @unchecked Sendable {
    static let shared = ExtrasDirectory()
    private let lock = NSLock()
    private var withExtras: Set<pid_t> = []
    private var without: Set<pid_t> = []

    func needsQuery(_ pid: pid_t, full: Bool) -> Bool {
        lock.withLock { full || !without.contains(pid) }
    }
    func record(_ pid: pid_t, hasExtras: Bool) {
        lock.withLock {
            if hasExtras { withExtras.insert(pid); without.remove(pid) }
            else { without.insert(pid); withExtras.remove(pid) }
        }
    }
    func forget(_ pid: pid_t) {
        lock.withLock { withExtras.remove(pid); without.remove(pid); failures[pid] = nil }
    }
    private var failures: [pid_t: Int] = [:]
    /// An app didn't answer. Returns true once it has failed often enough to stop asking it
    /// (apps that never answer accessibility requests at all), unless it's known to have icons.
    func recordFailure(_ pid: pid_t) -> Bool {
        lock.withLock {
            failures[pid, default: 0] += 1
            return failures[pid]! >= 3 && !withExtras.contains(pid)
        }
    }
}

enum MenuBarScanner {
    struct Context: Sendable {
        var ownPID: pid_t
        var previousVisibility: [String: Bool] = [:]
        /// Area covered by our own open panel (AX coords) — never hit-test inside it.
        var covered: CGRect?
        /// The physical notch (x range is all that matters), when the screen has one.
        var notch: CGRect?
        var agentPID: pid_t? = MenuBarScanner.menuBarAgentPID
        /// MenuBarAgent's current layout, read once per scan. Left nil here and read on the scan's
        /// background task (AppController.scan): an Accessibility read of the whole bar, which can
        /// take a few hundred ms under load and would stall the UI on the main thread.
        var layout: Layout? = nil
        /// Last scan's items per app, reused when an app is too busy to answer.
        var previousItems: [pid_t: [MenuBarItem]] = [:]
    }

    /// macOS 27 lays out every *enabled* status item in a MenuBarAgent slot. Each app's AX frame
    /// is centred on its slot. Slots that don't fit are stacked under the overflow chevron.
    struct Layout: Sendable {
        var slots: [CGRect]
        var chevron: CGRect?
        /// Icons macOS never hides (e.g. the camera/mic privacy indicator).
        var unhideable: [CGRect] = []
        /// Who each slot belongs to (parallel to `slots`): "id:<AXIdentifier>" for MenuBarAgent's
        /// own icons, "pid:<pid>" for apps' icons, "" when unknown (e.g. a drag placeholder).
        var owners: [String] = []
        /// Live Activity pills (also in `unhideable`): they sit between the notch and the «.
        var liveActivities: [CGRect] = []
    }

    static func isLiveActivity(_ identifier: String) -> Bool { identifier.hasPrefix("live-activity") }

    /// Is this child of MenuBarAgent's window a slot (one per enabled status item)? On macOS 27.0
    /// slots have no role; since 27.2 they're plain AXGroups. Not a slot: the « button, and a
    /// hosting view (an AXGroup with subrole AXHostingView, which lives inside a system item's slot).
    static func isSlot(_ e: AXUIElement) -> Bool {
        let role = AX.role(e)
        if role == (kAXButtonRole as String) { return false }
        if role == "AXGroup" { return AX.string(e, kAXSubroleAttribute) != "AXHostingView" }
        return true
    }

    /// Is this slot hidden by the system? Hidden slots are stacked under the overflow chevron
    /// (or, while the overflow is expanded, drawn left of the notch).
    static func isStacked(_ r: CGRect, notch: CGRect?, chevron: CGRect?) -> Bool {
        if let notch, r.maxX <= notch.minX + 1 { return true }
        if let chevron { return r.minX < chevron.maxX - 1 }
        if let notch { return r.minX < notch.maxX - 1 }
        return false
    }

    static func currentLayout() -> Layout? {
        guard let pid = menuBarAgentPID else { return nil }
        let app = AX.app(pid)
        var slots: [CGRect] = [], owners: [String] = [], unhideable: [CGRect] = [], liveActivities: [CGRect] = []
        var chevron: CGRect?
        for w in barWindows(AX.raw(app, kAXWindowsAttribute) as? [AXUIElement] ?? []) {
            for c in AX.children(w) {
                let role = AX.role(c)
                if role == (kAXButtonRole as String) {
                    let f = AX.frame(c)
                    let label = AX.string(c, kAXDescriptionAttribute) ?? ""
                    if label.contains("Menu Bar Items") || (f.height > 30 && f.width < 26) { chevron = f }
                    continue
                }
                guard isSlot(c) else { continue }
                let f = AX.frame(c)
                guard f.width > 0 else { continue }
                // A Live Activity (e.g. a delivery's progress, from iPhone): a pill MenuBarAgent
                // draws first thing right of the notch, before the «, and never hides.
                if role == (kAXMenuBarItemRole as String), let ident = AX.string(c, "AXIdentifier"), isLiveActivity(ident) {
                    slots.append(f)
                    owners.append("id:" + ident)
                    unhideable.append(f)
                    liveActivities.append(f)
                    continue
                }
                var owner = ""
                if let child = AX.children(c).first {
                    if AX.role(child) == "AXGroup",
                       let item = AX.children(child).first(where: { AX.role($0) == (kAXMenuBarItemRole as String) }),
                       let ident = AX.string(item, "AXIdentifier") {
                        owner = "id:" + ident
                        if DragGuard.unmovableIdentifiers.contains(ident) { unhideable.append(f) }
                    } else {
                        owner = "pid:\(AX.pid(child))"
                    }
                }
                slots.append(f)
                owners.append(owner)
            }
        }
        guard !slots.isEmpty else { return nil }
        return Layout(slots: slots, chevron: chevron, unhideable: unhideable, owners: owners, liveActivities: liveActivities)
    }

    /// Apps' icons as MenuBarAgent hosts them: the AXButton in each slot, owned by the app's pid.
    final class HostedButtons: @unchecked Sendable {
        let byPID: [pid_t: [AXUIElement]]
        /// False when MenuBarAgent didn't answer (busy) or a slot didn't hold its app's button:
        /// then an app missing from `byPID` may still have icons, and nothing can be said about it.
        let complete: Bool
        init(_ byPID: [pid_t: [AXUIElement]], complete: Bool = true) { self.byPID = byPID; self.complete = complete }
    }

    /// Since macOS 27.2, apps no longer answer AXExtrasMenuBar (they list the attribute but return
    /// kAXErrorNoValue). Their icons are still in MenuBarAgent's slot tree, each slot holding an
    /// AXButton that belongs to the owning app's pid, so read them from there instead. One read of
    /// the whole bar per scan, grouped by pid in slot order.
    static func hostedButtons(agentPID: pid_t?) -> HostedButtons {
        guard let agentPID else { return HostedButtons([:]) }
        var windows = AX.copy(AX.app(agentPID), kAXWindowsAttribute)
        if windows.error == .cannotComplete {
            // Busy (a loaded Mac, a re-layout): once more with more patience, as for apps.
            windows = AX.copy(AX.app(agentPID, timeout: 1.0), kAXWindowsAttribute)
        }
        guard let list = windows.value as? [AXUIElement], !list.isEmpty else {
            dlog("scan: MenuBarAgent's windows unreadable (\(windows.error.rawValue)); keeping apps' last icons")
            return HostedButtons([:], complete: false)
        }
        var out: [pid_t: [AXUIElement]] = [:]
        var complete = true
        for w in barWindows(list) {
            guard let slots = AX.copy(w, kAXChildrenAttribute).value as? [AXUIElement] else { complete = false; continue }
            for slot in slots where isSlot(slot) {
                guard let child = AX.children(slot).first else { complete = false; continue }
                let pid = AX.pid(child)
                guard pid > 0, pid != agentPID else { continue }
                // Not the button (a stale window, a slot being rebuilt): this app's icons are unknown.
                guard AX.role(child) == (kAXButtonRole as String) else { complete = false; continue }
                out[pid, default: []].append(child)
            }
        }
        if !complete { dlog("scan: MenuBarAgent's slots didn't all hold their apps' buttons; keeping apps' last icons") }
        return HostedButtons(out, complete: complete)
    }

    /// Reads every app's menu bar icons. Safe to call off the main thread.
    /// - Parameter full: re-query processes previously found to have no extras (slow; do it in the background).
    /// `complete` is false when some app's icons couldn't be read and its last known ones stand
    /// in (or, never seen before, it's missing): worth scanning again shortly.
    static func scan(apps: [RunningAppInfo], context: Context, full: Bool = false) -> (items: [MenuBarItem], complete: Bool) {
        let directory = ExtrasDirectory.shared
        let hosted = hostedButtons(agentPID: context.agentPID)
        // An app whose icon MenuBarAgent is hosting right now is always worth asking, even if an
        // earlier scan found nothing (e.g. it added its icon after launch).
        let candidates = apps.filter { $0.pid != context.ownPID && (directory.needsQuery($0.pid, full: full) || hosted.byPID[$0.pid] != nil) }
        // Query in parallel: most of the cost is IPC latency, not CPU.
        let lock = NSLock()
        var perApp: [[MenuBarItem]] = []
        var complete = hosted.complete
        DispatchQueue.concurrentPerform(iterations: candidates.count) { i in
            switch scanApp(candidates[i], context: context, hosted: hosted) {
            case .items(let items):
                directory.record(candidates[i].pid, hasExtras: true)
                lock.withLock { perApp.append(items) }
            case .none:
                directory.record(candidates[i].pid, hasExtras: false)
            case .busy:
                lock.withLock { complete = false }
                if directory.recordFailure(candidates[i].pid) { directory.record(candidates[i].pid, hasExtras: false) }
                else if let prev = context.previousItems[candidates[i].pid] { lock.withLock { perApp.append(prev) } }
            case .unknown:
                // MenuBarAgent didn't say: keep what we knew, and don't write the app off.
                if let prev = context.previousItems[candidates[i].pid] { lock.withLock { perApp.append(prev) } }
            }
        }
        return (perApp.flatMap { $0 }.sorted { $0.frame.minX < $1.frame.minX }, complete)
    }

    private enum Placement { case drawn, hidden, disabled }

    private enum AppScan { case items([MenuBarItem]), none, busy, unknown }

    private static func scanApp(_ app: RunningAppInfo, context: Context, hosted: HostedButtons) -> AppScan {
        if app.pid == context.agentPID { return agentItems(app, context: context) }
        var axApp = AX.app(app.pid)
        var err = AX.copy(axApp, "AXExtrasMenuBar")
        if err.error == .cannotComplete {
            // Busy app (or slow to answer): try once more with more patience before giving up.
            axApp = AX.app(app.pid, timeout: 1.0)
            err = AX.copy(axApp, "AXExtrasMenuBar")
        }
        if let v = err.value, CFGetTypeID(v) == AXUIElementGetTypeID() {
            return .items(items(app, elements: AX.children(unsafeBitCast(v, to: AXUIElement.self)), context: context))
        }
        // macOS 27.2+: the app no longer answers for its own icons; MenuBarAgent does.
        if let buttons = hosted.byPID[app.pid], !buttons.isEmpty {
            return .items(items(app, elements: buttons, context: context))
        }
        // Only a definite "no such attribute" means the app has no menu bar icons; a timeout
        // doesn't, so don't let it hide the app's icons until the next full scan.
        if err.error == .cannotComplete { return .busy }
        // Since 27.2 apps answer nothing for their icons and MenuBarAgent's slots are the only
        // place to find them: if those couldn't all be read, the app may well have icons.
        return hosted.complete ? .none : .unknown
    }

    /// Builds an app's items from its icon elements, in the app's own order (the ordinal in each
    /// item's id comes from that order).
    private static func items(_ app: RunningAppInfo, elements: [AXUIElement], context: Context) -> [MenuBarItem] {
        var result: [MenuBarItem] = []
        var ordinal = 0
        for child in elements {
            let target = pressableElement(in: child)
            let frame = AX.frame(target)
            guard frame.width > 1, frame.height > 1 else { continue }
            let ident = AX.string(target, "AXIdentifier")
            let detail = AX.string(target, kAXDescriptionAttribute) ?? AX.string(target, kAXTitleAttribute)
            // macOS's own overflow chevron is listed as a menu extra too — it's not an icon.
            if app.pid == context.agentPID, ident == nil, (detail ?? "").contains("Menu Bar Items") || frame.height > 30 { continue }
            let key = "\(app.bundleID ?? app.name)|\(ident ?? "#\(ordinal)")"
            ordinal += 1
            var item = MenuBarItem(
                id: key, pid: app.pid, bundleID: app.bundleID,
                appName: prettyName(app: app, identifier: ident, detail: detail),
                detail: detail, axIdentifier: ident, frame: frame, element: target,
                isVisible: false
            )
            item.help = AX.string(target, kAXHelpAttribute)
            switch placement(of: item, context: context) {
            case .drawn: item.isVisible = true
            case .hidden: item.isVisible = false
            case .disabled: continue // switched off in System Settings → Menu Bar: respect that
            }
            result.append(item)
        }
        return result
    }

    /// MenuBarAgent's own icons (Wi-Fi, Focus, Clock…), read from its slots rather than its
    /// AXExtrasMenuBar: that list leaves out icons while they're hidden (e.g. Focus), but each
    /// slot always holds its icon's element, and pressing it works even while it's hidden.
    private static func agentItems(_ app: RunningAppInfo, context: Context) -> AppScan {
        let axApp = AX.app(app.pid)
        guard let windows = AX.copy(axApp, kAXWindowsAttribute).value as? [AXUIElement] else { return .busy }
        var result: [MenuBarItem] = []
        for w in barWindows(windows) {
            for slot in AX.children(w) where isSlot(slot) {
                guard let group = AX.children(slot).first, AX.role(group) == "AXGroup",
                      let target = AX.children(group).first(where: { AX.role($0) == (kAXMenuBarItemRole as String) }) else { continue }
                let slotFrame = AX.frame(slot)
                guard slotFrame.width > 1 else { continue }
                let ident = AX.string(target, "AXIdentifier")
                let detail = AX.string(target, kAXDescriptionAttribute) ?? AX.string(target, kAXTitleAttribute)
                let frame = AX.frame(target)
                var item = MenuBarItem(
                    id: "\(app.bundleID ?? app.name)|\(ident ?? "@\(Int(slotFrame.width))")", pid: app.pid, bundleID: app.bundleID,
                    appName: prettyName(app: app, identifier: ident, detail: detail),
                    detail: detail, axIdentifier: ident, frame: frame.width > 1 ? frame : slotFrame, element: target,
                    isVisible: false)
                item.isVisible = !isStacked(slotFrame, notch: context.notch, chevron: context.layout?.chevron)
                item.isFixed = (ident.map(DragGuard.unmovableIdentifiers.contains) ?? false)
                    || !AX.actions(target).contains { $0.hasPrefix("Name:") }
                result.append(item)
            }
        }
        return .items(result)
    }

    /// Where an item really is. On macOS 27 (MenuBarAgent), purely from layout data:
    ///  - no slot centred on the item → switched off in System Settings → Menu Bar (never drawn);
    ///  - slot stacked under the overflow chevron → hidden by the system (doesn't fit);
    ///  - slot left of the notch → hidden, currently shown in the expanded overflow;
    ///  - otherwise drawn in the menu bar.
    /// Older systems fall back to hit-testing.
    private static func placement(of item: MenuBarItem, context: Context) -> Placement {
        let f = item.frame
        if let layout = context.layout {
            guard let slot = layout.slots.first(where: { abs($0.midX - f.midX) < 2 }) else {
                if let notch = context.notch, abs(f.minX - notch.maxX) < 2 { return .hidden } // overflow anchor
                return .disabled
            }
            return isStacked(slot, notch: context.notch, chevron: layout.chevron) ? .hidden : .drawn
        }
        if let covered = context.covered, covered.contains(CGPoint(x: f.midX, y: f.midY)) {
            // Under our own panel: don't hit-test ourselves; keep the last known answer.
            return (context.previousVisibility[item.id] ?? false) ? .drawn : .hidden
        }
        return isVisible(item, ownPID: context.ownPID) ? .drawn : .hidden
    }

    /// System extras hosted by MenuBarAgent are wrapped in an AXGroup; descend to the real item.
    private static func pressableElement(in e: AXUIElement) -> AXUIElement {
        if AX.role(e) == "AXGroup" {
            for c in AX.children(e) where AX.role(c) == kAXMenuBarItemRole as String { return c }
            if let first = AX.children(e).first { return first }
        }
        return e
    }

    private static func prettyName(app: RunningAppInfo, identifier: String?, detail: String?) -> String {
        // System menu extras are all owned by one agent process; their description is the useful name.
        let systemHosts = ["MenuBarAgent", "ControlCenter", "Control Center", "SystemUIServer"]
        if systemHosts.contains(app.name), let detail {
            return detail.components(separatedBy: ",").first ?? detail
        }
        return app.name
    }

    /// Hit-tests the item's centre to learn whether macOS actually drew it.
    /// Items that don't fit are dropped by the system,
    /// so whatever is at their stale position is something else.
    static func isVisible(_ item: MenuBarItem, ownPID: pid_t) -> Bool {
        let f = item.frame
        let onSomeScreen = NSScreen.screens.contains { NSScreen.toAX($0.frame).insetBy(dx: -1, dy: -1).contains(CGPoint(x: f.midX, y: f.midY)) }
        guard onSomeScreen else { return false }
        guard let hit = AX.hitTest(CGPoint(x: f.midX, y: f.midY)) else { return false }

        let hitPID = AX.pid(hit)
        if hitPID == ownPID { return false } // our own (widened) icon or hot zone sits where this item isn't

        var cursor: AXUIElement? = hit
        for _ in 0..<4 {
            guard let c = cursor else { break }
            if CFEqual(c, item.element) { return true }
            cursor = AX.element(c, kAXParentAttribute)
        }
        if hitPID == item.pid {
            let hf = AX.frame(hit)
            if hf.intersects(f), abs(hf.width - f.width) < 8 { return true }
        }
        return false
    }

    /// Presses a status item. Returns false only if the item can't be pressed at all.
    /// Note: AXPress on an item whose menu opens synchronously "times out" while the menu is
    /// tracking — that still means the press landed, so we treat it as success.
    static func press(_ item: MenuBarItem) -> Bool {
        let candidates = [item.element] + AX.children(item.element)
        for e in candidates where AX.actions(e).contains(kAXPressAction as String) {
            AXUIElementSetMessagingTimeout(e, 0.3)
            switch AXUIElementPerformAction(e, kAXPressAction as CFString) {
            case .success, .cannotComplete: return true
            default: continue
            }
        }
        return click(at: CGPoint(x: item.frame.midX, y: item.frame.midY))
    }

    /// A click that borrows the cursor for ~3 ms: no delay between down/up, no local-event
    /// suppression (which is what makes a warped cursor feel "stuck"), and the cursor is put
    /// back with a move event so any motion the user makes right after is honoured.
    static let quickSource: CGEventSource? = {
        let s = CGEventSource(stateID: .combinedSessionState)
        s?.localEventsSuppressionInterval = 0
        return s
    }()

    static func quickClick(at p: CGPoint) {
        guard let src = quickSource, let original = CGEvent(source: nil)?.location else { return }
        CursorHider.hide()
        defer { CursorHider.show(at: original) }
        for t in [CGEventType.leftMouseDown, .leftMouseUp] {
            guard let e = CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: p, mouseButton: .left) else { continue }
            e.setIntegerValueField(.eventSourceUserData, value: DragGuard.syntheticMarker) // ours, not the user's
            e.post(tap: .cghidEventTap)
        }
        // Posted HID events are processed asynchronously: wait (a few ms at most) until the
        // window server has actually moved the cursor for our click, then warp it back and
        // re-associate the mouse at once so the warp doesn't freeze pointer input for 250 ms.
        let deadline = Date().addingTimeInterval(0.04)
        while Date() < deadline {
            if let now = CGEvent(source: nil)?.location, abs(now.x - p.x) < 1, abs(now.y - p.y) < 1 { break }
            usleep(500)
        }
        usleep(1500)
        CGWarpMouseCursorPosition(original)
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    /// Synthesises a ⌘-drag (the system gesture for rearranging menu bar icons). Dropping at
    /// `target.minX + 4` places the icon immediately left of `target`. Takes ~0.2 s; the cursor
    /// is put back afterwards.
    static func commandDrag(from a: CGPoint, to b: CGPoint, slow: Bool = false) {
        guard let src = quickSource, let original = CGEvent(source: nil)?.location else { return }
        CursorHider.hide()
        defer { CursorHider.show(at: original) }
        func post(_ t: CGEventType, _ p: CGPoint, cmd: Bool = true) {
            guard let e = CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: p, mouseButton: .left) else { return }
            if cmd { e.flags = .maskCommand }
            e.setIntegerValueField(.eventSourceUserData, value: DragGuard.syntheticMarker)
            e.post(tap: .cghidEventTap)
        }
        // ~0.25 s in all (was ~0.5 s, which held the user's pointer that much longer). Tested on
        // macOS 27: MenuBarAgent only needs the drag to have started (a couple of dragged events
        // after the press) and the drop point to be under the cursor at release. The drag jumps
        // straight there and rests: sweeping across other icons made MenuBarAgent start making
        // room for each one, and under load it was still busy with that at the release and
        // dropped the icon on the way. `slow` (a retry) rests longer.
        let nudge: CGFloat = b.x < a.x ? -3 : 3
        post(.mouseMoved, a, cmd: false); usleep(10_000)
        post(.leftMouseDown, a); usleep(slow ? 80_000 : 45_000)
        post(.leftMouseDragged, CGPoint(x: a.x + nudge, y: a.y)); usleep(slow ? 30_000 : 15_000)
        post(.leftMouseDragged, CGPoint(x: a.x + 2 * nudge, y: a.y)); usleep(slow ? 30_000 : 15_000)
        for _ in 0..<(slow ? 5 : 3) {
            post(.leftMouseDragged, b); usleep(slow ? 60_000 : 35_000)
        }
        post(.leftMouseUp, b)
        usleep(25_000)
        CGWarpMouseCursorPosition(original)
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    static func click(at p: CGPoint) -> Bool {
        let src = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left),
              let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left)
        else { return false }
        down.post(tap: .cghidEventTap)
        usleep(30_000)
        up.post(tap: .cghidEventTap)
        return true
    }

    // MARK: MenuBarAgent (macOS 27+) layout introspection

    /// MenuBarAgent's pid. Looking it up walks every running app (~1 ms with names), and it's read
    /// for every layout read and several times a second by the « cover, so it's kept while that
    /// process lives (macOS relaunches it with a new pid if it ever quits).
    static var menuBarAgentPID: pid_t? {
        agentLock.lock(); defer { agentLock.unlock() }
        if let pid = cachedAgentPID, isMenuBarAgent(pid) { return pid }
        cachedAgentPID = NSWorkspace.shared.runningApplications.first {
            $0.localizedName == "MenuBarAgent" || ($0.bundleIdentifier ?? "").hasSuffix("MenuBarAgent")
        }?.processIdentifier
        return cachedAgentPID
    }
    private nonisolated(unsafe) static var cachedAgentPID: pid_t?
    private static let agentLock = NSLock()

    private static func isMenuBarAgent(_ pid: pid_t) -> Bool {
        var buf = [CChar](repeating: 0, count: 64)
        return proc_name(pid, &buf, UInt32(buf.count)) > 0 && String(cString: buf) == "MenuBarAgent"
    }

    /// Tuck's own status item frame (AX) as AppKit reports it, kept current by StatusIcon. AppKit
    /// always knows where our icon really is, so it tells the bar on screen from a stale one
    /// (see `barWindows`).
    static var ownFrameHint: CGRect? {
        get { hintLock.withLock { storedOwnFrame } }
        set { hintLock.withLock { storedOwnFrame = newValue } }
    }
    private nonisolated(unsafe) static var storedOwnFrame: CGRect?
    private static let hintLock = NSLock()

    /// MenuBarAgent's windows that make up the bar on screen. macOS 27.2 can keep a second, stale
    /// bar window for the same screen, with its own slots and its own « at other positions (seen
    /// 2026-12-03 on 27.2.1: two 1800×39 windows, their « 38 pt apart; Tuck's cover went over the
    /// stale one and left the real « showing, and the fit saw the stale slots as icons showing on
    /// its left). Accessibility and the window list describe both the same way.
    /// A stale copy can also sit at the very same positions (seen 2026-12-05: three identical
    /// windows after toggling the overflow; each toggle leaves one behind). Its slots hold each
    /// app's AXApplication instead of the app's button, so reading it found no app icons at all
    /// (every hidden icon missing from the notch) and never saw the overflow expand.
    /// So of the windows sharing a frame, keep the live one, whose slot for Tuck holds our button;
    /// among those (or if none), the one whose slot for Tuck is nearest where AppKit has our icon;
    /// failing that, the first. Windows with other frames (other screens) are kept as they are.
    static func barWindows(_ windows: [AXUIElement]) -> [AXUIElement] {
        guard windows.count > 1 else { return windows }
        var order: [String] = []
        var groups: [String: [AXUIElement]] = [:]
        for w in windows {
            let key = "\(AX.frame(w).integral)"
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(w)
        }
        guard groups.count < windows.count else { return windows }
        let me = ProcessInfo.processInfo.processIdentifier
        let own = ownFrameHint
        return order.compactMap { key -> AXUIElement? in
            guard let group = groups[key] else { return nil }
            guard group.count > 1 else { return group.first }
            var best: (window: AXUIElement, live: Bool, distance: CGFloat)?
            for w in group {
                for slot in AX.children(w) where isSlot(slot) {
                    guard let child = AX.children(slot).first, AX.pid(child) == me else { continue }
                    let live = AX.role(child) == (kAXButtonRole as String)
                    let f = AX.frame(slot)
                    let d = own.map { abs(f.minX - $0.minX) + abs(f.maxX - $0.maxX) } ?? 0
                    if let b = best, b.live && !live || b.live == live && b.distance <= d { continue }
                    best = (w, live, d)
                }
            }
            return best?.window ?? group.first
        }
    }

    /// macOS 27's own overflow toggle ("Show Hidden Menu Bar Items" / "Hide Menu Bar Items").
    /// Identified by its label when English, otherwise by its distinctive tall, narrow shape.
    static func overflowButton() -> CGRect? {
        guard let pid = menuBarAgentPID else { return nil }
        let app = AX.app(pid)
        for w in barWindows(AX.raw(app, kAXWindowsAttribute) as? [AXUIElement] ?? []) {
            for c in AX.children(w) where AX.role(c) == (kAXButtonRole as String) {
                let f = AX.frame(c)
                let label = AX.string(c, kAXDescriptionAttribute) ?? ""
                if label.contains("Menu Bar Items") || (f.height > 30 && f.width < 26) { return f }
            }
        }
        return nil
    }

    /// True when the system overflow is expanded (hidden items drawn left of the notch).
    static func overflowExpanded(leftOf x: CGFloat) -> Bool {
        guard let pid = menuBarAgentPID else { return false }
        return menuBarAgentSlots(pid: pid).contains { $0.width > 0 && $0.maxX <= x + 1 }
    }

    /// Frames of every item element MenuBarAgent is currently drawing.
    static func agentItemFrames(pid: pid_t) -> [CGRect] {
        var frames: [CGRect] = []
        func walk(_ e: AXUIElement, depth: Int) {
            for c in AX.children(e) {
                let role = AX.role(c)
                if role == "AXButton" || role == (kAXMenuBarItemRole as String) {
                    let f = AX.frame(c)
                    if f.width > 0 { frames.append(f) }
                } else if depth < 3 {
                    walk(c, depth: depth + 1)
                }
            }
        }
        let app = AX.app(pid)
        for w in barWindows(AX.raw(app, kAXWindowsAttribute) as? [AXUIElement] ?? []) { walk(w, depth: 0) }
        return frames
    }

    /// Frames of every slot MenuBarAgent is currently laying out (one per status item).
    static func menuBarAgentSlots(pid: pid_t) -> [CGRect] {
        let app = AX.app(pid)
        let windows = barWindows(AX.raw(app, kAXWindowsAttribute) as? [AXUIElement] ?? [])
        var slots: [CGRect] = []
        for w in windows {
            for c in AX.children(w) where isSlot(c) {
                let f = AX.frame(c)
                if f.width > 0 { slots.append(f) }
            }
        }
        return slots
    }
}

/// SF Symbol stand-ins for system extras when we don't have a captured glyph.
enum SystemSymbols {
    static func symbol(for identifier: String?) -> String? {
        guard let id = identifier?.lowercased() else { return nil }
        let table: [(String, String)] = [
            ("wifi", "wifi"), ("battery", "battery.75percent"), ("sound", "speaker.wave.2.fill"),
            ("volume", "speaker.wave.2.fill"), ("bluetooth", "dot.radiowaves.left.and.right"),
            ("clock", "clock"), ("controlcenter", "switch.2"), ("audiovideo", "video.fill"),
            ("focus", "moon.fill"), ("display", "sun.max.fill"), ("airdrop", "airplayaudio"),
            ("spotlight", "magnifyingglass"), ("siri", "waveform"), ("textinput", "keyboard"),
            ("timemachine", "clock.arrow.circlepath"), ("user", "person.crop.circle"),
            ("nowplaying", "play.fill"), ("screenmirroring", "rectangle.on.rectangle"),
            ("vpn", "network.badge.shield.half.filled"), ("accessibility", "accessibility"),
        ]
        return table.first { id.contains($0.0) }?.1
    }
}

/// Hides the cursor while Tuck's own synthetic click or drag briefly moves it (to the « or along
/// a ⌘-drag), so the user never sees it jump to the menu bar and back. A background app may only
/// hide the cursor once its window server connection has "SetsCursorInBackground" set.
enum CursorHider {
    @_silgen_name("_CGSDefaultConnection") private static func defaultConnection() -> Int32
    @_silgen_name("CGSSetConnectionProperty") private static func setProperty(_ cid: Int32, _ target: Int32, _ key: CFString, _ value: CFTypeRef) -> Int32

    private static let enabled: Bool = {
        let cid = defaultConnection()
        return setProperty(cid, cid, "SetsCursorInBackground" as CFString, kCFBooleanTrue) == 0
    }()

    static func hide() {
        guard enabled else { return }
        CGDisplayHideCursor(CGMainDisplayID())
    }

    /// Shows it again once it's really back at `original` (posted events and the warp back are
    /// applied asynchronously; showing earlier would flash it wherever it still is).
    static func show(at original: CGPoint) {
        guard enabled else { return }
        let deadline = Date().addingTimeInterval(0.05)
        while Date() < deadline {
            if let now = CGEvent(source: nil)?.location, abs(now.x - original.x) < 2, abs(now.y - original.y) < 2 { break }
            usleep(1000)
        }
        usleep(8000) // one more frame for the window server to draw it there
        CGDisplayShowCursor(CGMainDisplayID())
    }
}
