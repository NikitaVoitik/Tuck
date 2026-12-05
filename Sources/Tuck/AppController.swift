import AppKit
import ScreenCaptureKit
import ServiceManagement
import SwiftUI

@MainActor
final class AppController: NSObject, NSMenuDelegate {
    private let icon = StatusIcon()
    private let cover = ChevronCover()
    private let dragGuard = DragGuard()
    private let model: NotchModel
    private let notch: NotchWindowController
    private let glyphStore = GlyphStore()
    private let live = LiveMenuBarStream()
    private let ownPID = ProcessInfo.processInfo.processIdentifier
    private let statusMenu = NSMenu()
    private let recorder = DebugRecorder()
    private let freeze = MenuBarFreeze()

    private var lastVisibility: [String: Bool] = [:]
    private var permissionTimer: Timer?
    private var dismissalTimer: Timer?
    private var refreshDebounce: Timer?
    private var activationInFlight = false
    private var openGeneration = 0
    private var started = false

    private var liveEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "tuck.liveIcons2") as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: "tuck.liveIcons2") }
    }

    override init() {
        let screen = NotchGeometry.preferredScreen() ?? NSScreen.screens[0]
        model = NotchModel(geometry: NotchGeometry(screen: screen))
        notch = NotchWindowController(model: model)
        super.init()
    }

    func start() {
        statusMenu.delegate = self
        icon.onClick = { [weak self] event in
            guard let self else { return }
            let secondary = event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true
            // macOS (Screen Time) is hiding Tuck's windows: neither the notch nor the menu can
            // appear. The icon itself is drawn by macOS and still clickable, so take the user to
            // where Tuck can be allowed.
            if self.notch.isBlocked {
                dlog("icon clicked while blocked: opening Screen Time settings")
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Screen-Time-Settings.extension")!)
                return
            }
            if secondary { self.showStatusMenu() }
            else if self.model.isOpen { self.notch.close() }
            else { self.notch.open() }
        }

        model.onActivate = { [weak self] item, right in
            guard let self else { return }
            if self.model.isArranging { self.toggleTuck(item) } else { self.activate(item, rightClick: right) }
        }
        icon.onMoved = { [weak self] in self?.scheduleFit() }
        PointerHold.shared.panelClick = { [weak self] type, p, flags in
            self?.notch.handleHeldClick(type, at: p, flags: flags) ?? false
        }
        // A front app with many menus moves where the bar can start (its menus continue right of
        // the notch). Our icon doesn't move when that frees room, so check on every switch.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.frontAppChanged() }
        }
        dragGuard.menuBar = { [weak self] in
            guard let self else { return .zero }
            let n = self.notchAX
            return CGRect(x: n.maxX, y: n.minY, width: NSScreen.toAX(self.model.geometry.screenFrame).maxX - n.maxX, height: n.height + 2)
        }
        dragGuard.unmovableFrames = {
            guard let pid = MenuBarScanner.menuBarAgentPID,
                  let bar = AX.element(AX.app(pid, timeout: 0.1), "AXExtrasMenuBar") else { return [] }
            return AX.children(bar).compactMap { group in
                let item = AX.children(group).first ?? group
                guard let id = AX.string(item, "AXIdentifier"), DragGuard.unmovableIdentifiers.contains(id) else { return nil }
                return AX.frame(group)
            }
        }
        dragGuard.onUserDragStart = { [weak self] p in
            // If the user drags an icon into the tucked area, remember where it came from, so
            // untucking it later puts it back there.
            guard let self else { return }
            let order = self.visibleOrder(self.lastScan)
            self.userDrag = (Dictionary(uniqueKeysWithValues: order.map { ($0, self.followers(of: $0, order: order)) }), Date())
            _ = p
        }
        dragGuard.pressPointAfterShrinking = { [weak self] p in
            // Only a ⌘-press on the divider itself needs it narrow: macOS drags a copy of the whole
            // slot and cancels the drag once that copy would cross the notch. Any other icon is
            // dragged as is, so the hidden icons stay hidden (moving them is what arrange mode is for).
            guard let self, self.icon.isWide, !self.model.isArranging, !self.moveInFlight,
                  let own = self.icon.frameAX, own.contains(p) else { return nil }
            // Its glyph sits at the right end, which stays put when it shrinks.
            return CGPoint(x: own.maxX - 12, y: p.y)
        }
        dragGuard.shrink = { [weak self] done in
            guard let self else { done(); return }
            dlog("user ⌘-drag of the divider: narrowing it first")
            self.icon.reveal()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { done() }
        }
        dragGuard.onUserDragEnd = { [weak self] in
            // Re-fit once the drop has settled (moves while the button is down are deferred).
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self?.scheduleFit() }
        }
        dragGuard.start()
        // Screen Time Downtime (or anything else) keeps Tuck's windows off screen: the notch can't
        // open, so don't keep icons hidden where nobody can reach them. Tuck them again after.
        notch.onBlockedChange = { [weak self] blocked in
            guard let self else { return }
            if blocked { self.icon.reveal(); dlog("blocked by macOS: icons back in the menu bar") }
            else { dlog("unblocked: tucking again"); self.scheduleFit() }
        }
        cover.onClick = { [weak self] e in self?.icon.onClick?(e) } // it sits over the divider's start too
        icon.onFrameChange = { [weak self] in
            guard let self, let own = self.icon.frameAX else { return }
            self.cover.follow(dividerMinX: own.minX)
            self.scheduleCoverRefresh(after: 0.5)
        }
        // The wallpaper behind the « cover can change with the space, appearance, or time.
        let wsCenter = NSWorkspace.shared.notificationCenter
        // Another space can have another wallpaper: the old backdrop would show as a block, so
        // drop it at once (macOS's « shows for a moment) and redo it for the new space.
        wsCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.cover.resetHiddenBar(); self?.cover.hide(); self?.scheduleCoverRefresh(after: 0.35) }
        }
        wsCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleCoverRefresh() }
        }
        let dnc = DistributedNotificationCenter.default()
        // Aerial wallpapers play on the lock screen and come to rest on a new frame after unlocking.
        for name in ["AppleInterfaceThemeChangedNotification", "com.apple.screenIsUnlocked"] {
            dnc.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleCoverRefresh(after: 1.5) }
            }
        }
        // Wallpapers also change on their own (aerials, time-of-day, rotation): re-take the tiny
        // backdrop every few seconds, so a mismatch never lasts.
        coverTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.model.isOpen, self.notch.coveredAXRect == nil else { return }
                Task { await self.cover.refreshBackdrop() }
            }
        }
        coverTimer?.tolerance = 1
        model.onArrange = { [weak self] in self?.model.statDetail = nil; self?.toggleArranging() }
        model.onOpenActivityMonitor = { [weak self] in self?.openActivityMonitor() }
        placeBuiltInsInOrder()
        model.onGrantAccessibility = { [weak self] in self?.requestAccessibility() }
        model.onGrantScreen = { [weak self] in self?.requestScreenRecording() }
        model.onOpenMenu = { [weak self] in
            guard let self else { return }
            // Run on the next turn so the click that triggered this finishes first.
            DispatchQueue.main.async { self.notch.popUpMenu(self.statusMenu, below: "menu") }
        }

        notch.onPrepareOpen = { [weak self] in self?.prepareOpen() }
        notch.onWillOpen = { [weak self] in self?.notchWillOpen() }
        notch.onDidClose = { [weak self] in self?.notchDidClose() }
        // Hide macOS's expanded overflow *before* the panel shrinks, so it never flashes beside it.
        notch.beforeClose = { [weak self] done in
            self?.liveGuard?.invalidate()
            guard let self, !self.activationInFlight,
                  MenuBarScanner.overflowExpanded(leftOf: self.model.geometry.notchRect.minX) else { done(); return }
            Task {
                await self.live.stop()
                await self.setSystemOverflow(expanded: false)
                try? await Task.sleep(nanoseconds: 70_000_000) // let MenuBarAgent redraw
                done()
            }
        }

        live.onGlyphs = { [weak self] glyphs in
            Task { @MainActor in
                // Frames grabbed while macOS had collapsed the overflow show whatever was behind it.
                guard let self, self.liveValid else { return }
                self.apply(glyphs: glyphs, persist: false)
            }
        }

        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                    ExtrasDirectory.shared.forget(app.processIdentifier) // re-query on next scan
                    if app.bundleIdentifier == "com.apple.MenuBarAgent" || app.localizedName == "MenuBarAgent" {
                        dlog("MenuBarAgent \(name == NSWorkspace.didLaunchApplicationNotification ? "launched" : "quit")")
                        MainActor.assumeIsolated { self?.cover.hide(); self?.scheduleFit() }
                    }
                }
                MainActor.assumeIsolated { self?.scheduleRefresh() }
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleRefresh() }
        }

        // Fan control: install the helper (one password prompt) without waiting for a click.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.model.fanControl.installAutomatically() }

        // Test hook: `notifyutil`-style distributed notification with a command string.
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.talialabs.tuck.debug"), object: nil, queue: .main) { [weak self] note in
            let cmd = note.object as? String ?? ""
            MainActor.assumeIsolated {
                guard let self else { return }
                dlog("debug cmd: \(cmd)")
                if cmd == "arrange" { self.toggleArranging() }
                else if cmd == "fans" { self.model.fanControl.enable() }
                else if cmd.hasPrefix("fan ") {
                    // "fan <index> <rpm|auto>", "fan read"
                    let p = cmd.split(separator: " ").map(String.init)
                    if p.count == 2, p[1] == "read" {
                        for (i, f) in SensorReader().read(cpu: []).fans.enumerated() {
                            dlog("fan \(i): \(Int(f.rpm)) rpm, target \(f.target.map { "\(Int($0))" } ?? "-"), manual \(f.manual), state \(self.model.fanControl.state), error \(self.model.fanControl.error ?? "-")")
                        }
                    } else if p.count == 3, let i = Int(p[1]) {
                        if p[2] == "auto" { self.model.fanControl.setAutomatic(fan: i) }
                        else if let r = Int(p[2]) { self.model.fanControl.setSpeed(fan: i, rpm: r) }
                    }
                }
                else if cmd.hasPrefix("detail ") { self.showDetail(StatKind(rawValue: String(cmd.dropFirst(7)))) }
                else if cmd.hasPrefix("render ") {
                    // "render <cpu|ram|gpu|temperature> <path>": the detail view drawn off-screen
                    // with live data (no panel, no screen capture).
                    let parts = cmd.split(separator: " ", maxSplits: 2).map(String.init)
                    guard parts.count == 3, let kind = StatKind(rawValue: parts[1]) else { return }
                    let stats = self.model.systemStats
                    stats.refreshDetail(for: kind) {
                        let before = Set(self.model.controls.keys)
                        let view = StatDetailView(model: self.model, feed: stats.detail, fans: self.model.fanControl, kind: kind)
                            .padding(16)
                            .frame(width: NotchModel.detailContent.width + 32, height: NotchModel.detailContent.height + 32)
                            .background(Color.black)
                            .environment(\.colorScheme, .dark)
                        let r = ImageRenderer(content: view)
                        r.scale = 2
                        if let img = r.cgImage {
                            try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: parts[2]))
                            dlog("render saved \(parts[2])")
                        }
                        // Drop the buttons the off-screen view registered: they aren't on screen.
                        for id in Set(self.model.controls.keys).subtracting(before) { self.model.controls[id] = nil }
                        if self.model.statDetail == nil { stats.detailKind = nil }
                    }
                }
                else if cmd.hasPrefix("panelshot ") {
                    let path = String(cmd.dropFirst(10))
                    let r = NSScreen.toAX(self.model.openWindowFrame)
                    Task {
                        if let img = await SafeCapture.image(in: r) {
                            try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                            dlog("panelshot saved \(path)")
                        }
                    }
                }
                else if cmd.hasPrefix("shotr ") {
                    // "shotr x y w h path" (AX coords)
                    let p = cmd.split(separator: " ").map(String.init)
                    if p.count == 6, let x = Double(p[1]), let y = Double(p[2]), let w = Double(p[3]), let h = Double(p[4]) {
                        Task {
                            if let img = await SafeCapture.image(in: CGRect(x: x, y: y, width: w, height: h)) {
                                try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: p[5]))
                                dlog("shot saved \(p[5])")
                            }
                        }
                    }
                }
                else if cmd.hasPrefix("shot ") {
                    let path = String(cmd.dropFirst(5))
                    Task {
                        let strip = CGRect(x: 700, y: 0, width: 600, height: 40)
                        if let img = await SafeCapture.image(in: strip) {
                            try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                            dlog("shot saved \(path)")
                        }
                    }
                }
                else if cmd == "cover" { Task { await self.updateCover(force: true); dlog("cover updated") } }
                else if cmd == "close" { self.notch.close() }
                else if cmd == "open" { self.notch.open() }
                else if cmd.hasPrefix("pv ") {
                    // Cover only (no move): "pv <id>" shows the dead-zone cover for 1.2 s.
                    let id = String(cmd.dropFirst(3))
                    if let item = self.lastScan.first(where: { $0.id == id }) {
                        Task {
                            _ = item
                            let ok = await self.coverDeadZone()
                            dlog("pv: previewed \(ok)")
                            try? await Task.sleep(nanoseconds: 1_200_000_000)
                            self.endMovePreview()
                        }
                    }
                }
                else if cmd == "layout" {
                    Task {
                        let all = await self.scan()
                        let l = self.lastLayout
                        dlog("layout slots: \((l?.slots ?? []).map { "\(Int($0.minX))+\(Int($0.width))" }) chevron=\(String(describing: l?.chevron)) own=\(String(describing: self.icon.frameAX)) length=\(self.icon.item.length)")
                        for i in all where i.isVisible { dlog("layout item: \(i.displayName) frame=\(i.frame)") }
                    }
                }
                else if cmd == "pin" { self.notch.debugPinned = true; self.notch.open() }
                else if cmd == "unpin" { self.notch.debugPinned = false; self.notch.close() }
                else if cmd == "hotoff" { self.notch.debugHideHotZoneBehindAppKit() }
                else if cmd == "hotcheck" { self.notch.ensureHotZone("debug") }
                else if cmd == "foreground" { self.registerWithScreenTime() }
                else if cmd == "grantscreen" { self.requestScreenRecording() }
                else if cmd == "expand" { Task { await self.setSystemOverflow(expanded: true) } }
                else if cmd == "collapse" { Task { await self.setSystemOverflow(expanded: false) } }
                else if cmd.hasPrefix("wincap ") {
                    let dir = String(cmd.dropFirst(7))
                    Task {
                        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else { dlog("wincap: no content"); return }
                        for w in content.windows where w.windowLayer == 25 || (w.frame.height <= 40 && w.frame.minY < 2) {
                            let name = "\(w.owningApplication?.applicationName ?? "?")-\(w.windowID)"
                            let cfg = SCStreamConfiguration()
                            cfg.width = Int(w.frame.width * 2); cfg.height = Int(w.frame.height * 2)
                            cfg.showsCursor = false
                            let img = await SafeCapture.image(filter: SCContentFilter(desktopIndependentWindow: w), configuration: cfg)
                            dlog("wincap: \(name) layer=\(w.windowLayer) onscreen=\(w.isOnScreen) frame=\(w.frame) img=\(img.map { "\($0.width)x\($0.height)" } ?? "nil")")
                            if let img { try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/\(name).png")) }
                        }
                    }
                }
                else if cmd.hasPrefix("block ") {
                    self.notch.debugBlockedUntil = Date().addingTimeInterval(Double(cmd.dropFirst(6)) ?? 10)
                    self.notch.ensureHotZone("debug block")
                }
                else if cmd.hasPrefix("record ") {
                    let parts = cmd.split(separator: " ")
                    let secs = parts.count > 2 ? Double(parts[2]) ?? 10 : 10
                    Task { await self.recorder.start(dir: String(parts[1]), seconds: secs) }
                }
                else if cmd.hasPrefix("holdtest") {
                    let secs = Double(cmd.split(separator: " ").last ?? "2") ?? 2
                    Task {
                        dlog("holdtest: begin")
                        await self.withPointerHeld { try? await Task.sleep(nanoseconds: UInt64(secs * 1e9)) }
                        dlog("holdtest: end")
                    }
                }
                else if cmd == "scan" {
                    Task {
                        let all = await self.scan()
                        let own = self.icon.frameAX ?? .zero
                        dlog("scan: own=\(own) length=\(self.icon.item.length) chevron=\(String(describing: self.lastLayout?.chevron)) expanded=\(MenuBarScanner.overflowExpanded(leftOf: self.model.geometry.notchRect.minX))")
                        for i in all { dlog("scan:   \(i.displayName) [\(i.id)] frame=\(i.frame) visible=\(i.isVisible)") }
                        dlog("scan: tucked=\(self.tucked(from: all).map(\.displayName))")
                    }
                }
                else if cmd == "activities" {
                    let stats = self.model.systemStats
                    let now = Date.timeIntervalSinceReferenceDate
                    dlog("activities: last \(Int(stats.activityLog.span(now: now))) s, background=\(stats.recordsInBackground)")
                    for s in stats.activityLog.summary(now: now).prefix(15) {
                        let a = s.activity
                        let thread = a.thread.map { id in " thread=\(self.model.threads.info[id]?.title ?? id)\(a.threadIsDirect ? "" : " (started from)") url=\(self.model.threads.url(for: id)?.absoluteString ?? "-")" } ?? ""
                        dlog(String(format: "activities:   avg %5.1f%%  peak %5.0f%%  %@%@ [%@]%@", s.average * 100, s.peak * 100, a.title, a.subject.map { " · \($0)" } ?? "", a.kind.rawValue, thread))
                    }
                    self.model.threads.want(stats.activityLog.summary(now: now).prefix(15).compactMap(\.activity.thread))
                }
                else if cmd.hasPrefix("openthread ") {
                    self.model.threads.open(String(cmd.dropFirst(11)))
                }
                else if cmd == "state" {
                    dlog("state: stats=\(self.model.systemStats.values.map { "\($0.key.rawValue)=\(String(format: "%.3f", $0.value))" }.sorted()) screenRec=\(LiveMenuBarStream.hasPermission) cover=\(self.cover.isEnabled) open=\(self.model.isOpen) arranging=\(self.model.isArranging) live=\(self.model.isLive) length=\(self.icon.item.length) own=\(String(describing: self.icon.frameAX)) items=\(self.model.items.map { "\($0.displayName)\(self.model.tuckedIDs.contains($0.id) ? "*" : "")" })")
                }
                else if cmd == "mbadump" {
                    Task.detached {
                        guard let pid = MenuBarScanner.menuBarAgentPID else { return }
                        func dump(_ e: AXUIElement, _ depth: Int) {
                            guard depth < 5 else { return }
                            var names: CFArray?
                            AXUIElementCopyAttributeNames(e, &names)
                            var parts: [String] = []
                            for n in (names as? [String]) ?? [] where n != "AXChildren" && n != "AXParent" && n != "AXTopLevelUIElement" && n != "AXWindow" {
                                if let v = AX.raw(e, n) { let d = String(describing: v); if d.count < 120 { parts.append("\(n)=\(d)") } }
                            }
                            dlog("mba \(String(repeating: "  ", count: depth))\(AX.role(e) ?? "?") pid=\(AX.pid(e)) \(parts.joined(separator: " "))")
                            for c in AX.children(e) { dump(c, depth + 1) }
                        }
                        for w in (AX.raw(AX.app(pid), kAXWindowsAttribute) as? [AXUIElement]) ?? [] {
                            for c in AX.children(w) where AX.frame(c).minX < 1150 && AX.frame(c).maxX > 1000 { dump(c, 0) }
                        }
                    }
                }
                else if cmd == "controls" { dlog("controls: \(self.model.controls.map { "\($0.key)=\($0.value.frame.integral)" }.sorted())") }
                else if cmd.hasPrefix("press ") { self.model.controls[String(cmd.dropFirst(6))]?.action() }
                else if cmd == "items" { dlog("items: \(self.model.items.map { "\($0.displayName)[\($0.id)] tucked=\(self.model.tuckedIDs.contains($0.id))" })") }
                else if cmd.hasPrefix("toggle "), let item = self.model.items.first(where: { $0.id == String(cmd.dropFirst(7)) }) { self.toggleTuck(item) }
            }
        }

        if model.axGranted {
            Task { await initialPass() }
        } else {
            requestAccessibility()
        }
    }

    // MARK: Permissions

    private func requestAccessibility() {
        AX.requestTrust()
        permissionTimer?.invalidate()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else { t.invalidate(); return }
                if AX.isTrusted {
                    t.invalidate()
                    self.model.axGranted = true
                    Task { await self.initialPass() }
                }
            }
        }
    }

    private func requestScreenRecording() {
        if model.awaitingRelaunch { relaunch(); return }
        notch.close()
        if !CGRequestScreenCaptureAccess() {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
        }
        model.screenGranted = LiveMenuBarStream.hasPermission
        // macOS only applies a new Screen Recording grant to a fresh process.
        if !model.screenGranted { model.awaitingRelaunch = true }
    }

    private func relaunch() {
        let path = Bundle.main.bundlePath
        icon.reveal()
        Task {
            await setSystemOverflow(expanded: false)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "sleep 0.7; /usr/bin/open \"$0\"", path]
            try? p.run()
            NSApp.terminate(nil)
        }
    }

    // MARK: Lifecycle

    private func initialPass() async {
        guard !started else { return }
        started = true
        // A previous run may have left macOS's overflow expanded; start from the normal bar.
        try? await Task.sleep(nanoseconds: 500_000_000)
        await setSystemOverflow(expanded: false)
        try? await Task.sleep(nanoseconds: 200_000_000)
        let all = await scan(full: true)
        await snapshot(all.filter(\.isVisible)) // seeds the icon cache for icons that get hidden later
        await fitDivider()
    }

    // MARK: Divider

    private var fitDebounce: Timer?
    private var repairedThisLaunch = false

    /// Fitting is paused while anything else is rearranging the bar.
    private var fitSuspended: Bool { model.isArranging || model.isOpen || activationInFlight || moveInFlight || arrangeBusy || notch.isBlocked }

    private func scheduleFit() {
        fitDebounce?.invalidate()
        // Pushed out of the bar (hidden icons are showing right now): no time to lose.
        let pushedOut = hiddenIconsShowing()
        fitDebounce = Timer.scheduledTimer(withTimeInterval: pushedOut ? 0.02 : 0.25, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.model.axGranted, !self.fitSuspended, !self.icon.isFitting else { return }
                // Never resize under a drag in progress (e.g. the user ⌘-dragging an icon).
                if NSEvent.pressedMouseButtons != 0 { self.scheduleFit(); return }
                Task { await self.fitDivider() }
            }
        }
    }

    private var notchAX: CGRect { NSScreen.toAX(model.geometry.notchRect) }

    // MARK: Bar watch

    /// MenuBarAgent's accessibility notifications (a slot created, destroyed or re-hosted, the «
    /// appearing): the bar changed without moving Tuck's own icon, e.g. a Live Activity pill
    /// going away, which frees room and lets hidden icons show. No polling: one layout read per
    /// burst of notifications, and a refit only if icons are showing that should be hidden.
    private var barObserver: AXObserver?
    private var barObserverPID: pid_t = 0
    private var barChangeWork: DispatchWorkItem?

    func watchBar() {
        guard model.axGranted, let pid = MenuBarScanner.menuBarAgentPID else { return }
        guard barObserver == nil || barObserverPID != pid else { return }
        if let old = barObserver { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(old), .defaultMode) }
        barObserver = nil
        var observer: AXObserver?
        let callback: AXObserverCallback = { _, element, _, refcon in
            guard let refcon else { return }
            // MBA also relays the front app's notifications (it hosts its remote UI): only MBA's own.
            var pid: pid_t = 0
            AXUIElementGetPid(element, &pid)
            let app = Unmanaged<AppController>.fromOpaque(refcon).takeUnretainedValue()
            MainActor.assumeIsolated { if pid == app.barObserverPID { app.barChanged() } }
        }
        guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return }
        let root = AX.app(pid)
        let me = Unmanaged.passUnretained(self).toOpaque()
        for n in [kAXUIElementDestroyedNotification, kAXCreatedNotification, kAXLayoutChangedNotification, kAXValueChangedNotification] {
            AXObserverAddNotification(observer, root, n as CFString, me)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        barObserver = observer
        barObserverPID = pid
    }

    private func barChanged() {
        // One look per burst, 0.6 s after it starts (a steady stream can't postpone it forever).
        guard barChangeWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.barChangeWork = nil
                guard let self, !self.fitSuspended, !self.icon.isFitting else { return }
                guard self.hiddenIconsShowing() else { dlog("bar changed: all tucked"); return }
                dlog("bar changed: icons showing that should be hidden → refit")
                self.scheduleFit()
            }
        }
        barChangeWork = work
        // Let the change finish (MBA animates, AX lags by up to 0.5 s).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    private var frontAppCheck: DispatchWorkItem?
    private var menuWatch: Timer?
    private var failedFits = 0

    /// While the front app's menus reach past the notch, they decide where the bar can start, and
    /// an app can shorten its menus without any notification (no app switch, our icon doesn't
    /// move). Only in that case, look again every 2 s; otherwise nothing runs.
    private func updateMenuWatch() {
        let minimal = notchAX.maxX + 20
        guard let fitted = icon.fittedStart, fitted > minimal + 0.5 else {
            menuWatch?.invalidate(); menuWatch = nil
            return
        }
        guard menuWatch == nil else { return }
        let t = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.fitSuspended, let fitted = self.icon.fittedStart else { return }
                let notch = self.notchAX
                Task {
                    let start = await Task.detached { StatusIcon.barStart(notch: notch) }.value
                    if abs(start - fitted) > 0.5 {
                        dlog("front app's menus changed the bar start \(Int(fitted)) → \(Int(start))")
                        self.scheduleFit()
                    }
                }
            }
        }
        t.tolerance = 0.5
        menuWatch = t
    }

    private func frontAppChanged() {
        cover.resetHiddenBar()
        frontAppCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.model.axGranted, !self.fitSuspended, let fitted = self.icon.fittedStart else { return }
                let notch = self.notchAX
                Task {
                    let start = await Task.detached { StatusIcon.barStart(notch: notch) }.value
                    if abs(start - fitted) > 0.5 {
                        dlog("front app moved the bar start \(Int(fitted)) → \(Int(start))")
                        self.scheduleFit()
                    }
                }
            }
        }
        frontAppCheck = work
        // Give the new app a moment to hand its menus to MenuBarAgent.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    /// Is the divider out of place right now: pushed out of the bar, or with icons showing on
    /// its left that should be hidden? (Cheap: one read of MenuBarAgent's layout.)
    private func hiddenIconsShowing() -> Bool {
        guard let own = icon.frameAX, let layout = MenuBarScanner.currentLayout() else { return false }
        let notch = notchAX
        if MenuBarScanner.isStacked(own, notch: notch, chevron: layout.chevron) { return true }
        return layout.slots.contains { slot in
            slot.maxX <= own.minX + 1 && !MenuBarScanner.isStacked(slot, notch: notch, chevron: layout.chevron)
                && !layout.unhideable.contains { abs($0.midX - slot.midX) < 2 }
        }
    }

    private func fitDivider() async {
        // Without MenuBarAgent (macOS 26 and earlier) the divider fits by measurement (StatusIcon.legacyFit).
        guard model.axGranted, !fitSuspended else { await refresh(); return }
        watchBar()
        let result = await icon.fit(notch: notchAX)
        dlog("fit result \(result) length=\(icon.item.length)")
        updateMenuWatch()
        // A fit that ran out of passes (the bar kept changing under it) gets another go, a few times.
        if result == .failed, failedFits < 3 {
            failedFits += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.scheduleFit() }
        } else if result != .failed {
            failedFits = 0
        }
        if result == .cancelled && NSEvent.pressedMouseButtons != 0 { scheduleFit() }
        await updateCover()
        if result == .misplaced && !repairedThisLaunch && userIsIdle {
            repairedThisLaunch = true
            await placeDividerAtStartOfBar()
            if !fitSuspended { _ = await icon.fit(notch: notchAX) }
        }
        await refresh()
    }

    private var userIsIdle: Bool {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!) > 1.5
    }

    /// macOS put Tuck's icon where it doesn't fit (e.g. far left on a full bar). Move it to the
    /// start of the visible bar, so the icons already hidden by the system stay on its left.
    private func placeDividerAtStartOfBar() async {
        let notch = notchAX
        icon.reveal()
        guard await setSystemOverflow(expanded: true) else { return }
        try? await Task.sleep(nanoseconds: 300_000_000)
        let layout = await Task.detached { MenuBarScanner.currentLayout() }.value
        defer { Task { await self.setSystemOverflow(expanded: false) } }
        guard let layout, let own = icon.frameAX,
              let first = layout.slots.filter({ !MenuBarScanner.isStacked($0, notch: notch, chevron: layout.chevron) && $0.minX > own.maxX })
                .min(by: { $0.minX < $1.minX })
        else { return }
        dlog("repair: moving Tuck from \(own) to left of slot \(first)")
        await move(from: CGPoint(x: own.midX, y: 15), to: CGPoint(x: first.minX + 4, y: 15))
        try? await Task.sleep(nanoseconds: 250_000_000)
    }

    private var moveInFlight = false

    // MARK: Covering macOS's « overflow button

    private var coverTimer: Timer?
    private var coverDebounce: Timer?

    private func updateCover(force: Bool = false, attempt: Int = 0) async {
        guard !model.isOpen else { return } // the panel would be in the shot; redone after closing
        // The panel (and its shadow, which darkens the bar) stays on screen while it animates
        // closed: measuring the bar's tint then gives a dark patch. Wait until it's gone.
        if notch.coveredAXRect != nil {
            guard attempt < 10 else { return }
            try? await Task.sleep(nanoseconds: 150_000_000)
            await updateCover(force: force, attempt: attempt + 1)
            return
        }
        let layout = await Task.detached { MenuBarScanner.currentLayout() }.value
        let chevron = layout?.chevron
        // Hidden icons aren't drawn, so the bar between the notch (or a Live Activity pill right
        // of it) and the chevron is blank.
        var blank: CGRect?
        if let chevron {
            let pills = (layout?.liveActivities ?? []).filter { $0.maxX <= chevron.minX + 1 }.map(\.maxX)
            let left = max(notchAX.maxX, pills.max() ?? 0) + 3, right = chevron.minX - 3
            if right - left >= 4 { blank = CGRect(x: max(left, right - 12), y: chevron.minY, width: min(12, right - left), height: chevron.height) }
        }
        await cover.update(chevron: chevron, blank: blank, divider: icon.frameAX, force: force)
    }

    private func scheduleCoverRefresh(after delay: TimeInterval = 0.8) {
        coverDebounce?.invalidate()
        coverDebounce = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { await self.updateCover(force: true) }
            }
        }
    }

    /// ⌘-drags a menu bar icon (the system gesture for rearranging), with the notch panel
    /// letting the synthetic events through and staying open.
    private func move(from: CGPoint, to: CGPoint, slow: Bool = false) async {
        moveInFlight = true
        await withPointerHeld {
            await Task.detached { MenuBarScanner.commandDrag(from: from, to: to, slow: slow) }.value
        }
        moveInFlight = false
    }

    /// Runs one of Tuck's own pointer actions (a ⌘-drag, a click on macOS's « button). Meanwhile
    /// the notch panel lets those events through, and the user's real pointer input is held back
    /// rather than leaking through the panel to whatever is underneath. Afterwards the cursor is
    /// put where the user's own motion took it, and their clicks are delivered where they made them.
    /// Tuck's own pointer actions run one at a time: two at once would end each other's hold and
    /// override each other's panel passthrough.
    private var pointerBusy = false
    private var pointerWaiters: [CheckedContinuation<Void, Never>] = []

    private func withPointerHeld(settle: UInt64 = 50_000_000, _ body: () async -> Void) async {
        while pointerBusy { await withCheckedContinuation { pointerWaiters.append($0) } }
        pointerBusy = true
        defer {
            pointerBusy = false
            if !pointerWaiters.isEmpty { pointerWaiters.removeFirst().resume() }
        }
        notch.holdOpen = true
        // Hold the user's input first, then let Tuck's own events through the panel: the other
        // way round, a click in between would fall through the panel to whatever is underneath.
        PointerHold.shared.begin()
        notch.setPassthrough(true)
        cover.setPassthrough(true)
        // ignoresMouseEvents reaches the window server asynchronously: without this, Tuck's own
        // click can still land on the panel or on the « cover instead of the menu bar beneath.
        try? await Task.sleep(nanoseconds: settle)
        await body()
        // The panel takes clicks again before the user's held-back clicks are delivered to it.
        // The window server applies that a moment later, so keep holding briefly: a click let
        // through right away could still fall through the panel.
        cover.setPassthrough(false)
        notch.setPassthrough(false)
        // Held clicks over the panel go to it directly (PointerHold.end), so this only covers
        // clicks elsewhere and the ones you make right after.
        try? await Task.sleep(nanoseconds: 60_000_000)
        PointerHold.shared.end()
        notch.holdOpen = false
    }




    // MARK: Live capture guard

    private var liveSlotOrder: [String: [String]] = [:]

    private func slotOwnerKey(_ item: MenuBarItem) -> String {
        if item.pid == MenuBarScanner.menuBarAgentPID, let ident = item.axIdentifier { return "id:" + ident }
        return "pid:\(item.pid)"
    }

    /// The 24 pt band icons are drawn in, centred in the bar (the same for every icon, so every
    /// glyph has the same height).
    static func iconBand(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: (r.midY - 12).rounded(), width: r.width, height: 24) }

    /// Where each live item is drawn right now, read from MenuBarAgent's slot layout.
    private func liveTargets() -> [LiveMenuBarStream.Target]? {
        guard let layout = MenuBarScanner.currentLayout(), layout.owners.count == layout.slots.count else { return nil }
        let notchMinX = notchAX.minX
        var byOwner: [String: [CGRect]] = [:]
        for (slot, owner) in zip(layout.slots, layout.owners) where slot.maxX <= notchMinX + 1 && slot.minX >= 0 && !owner.isEmpty {
            byOwner[owner, default: []].append(slot)
        }
        var out: [LiveMenuBarStream.Target] = []
        for (owner, ids) in liveSlotOrder {
            let slots = (byOwner[owner] ?? []).sorted { $0.minX < $1.minX }
            guard slots.count == ids.count else { continue } // mid re-layout: skip this owner
            for (id, slot) in zip(ids, slots) { out.append(.init(id: id, frame: Self.iconBand(slot))) }
        }
        return out.isEmpty ? nil : out
    }

    /// macOS collapses its expanded overflow ~1 s after the pointer leaves the menu bar, and it
    /// can't be reopened without moving the user's cursor. So live capture just stops then;
    /// tiles keep their last good image. This only reads state; it never sends events.
    private var liveGuard: Timer?
    private var liveValid = true

    private func startLiveGuard() {
        liveGuard?.invalidate()
        liveValid = true
        let gen = openGeneration
        liveGuard = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, self.model.isOpen, gen == self.openGeneration else { t.invalidate(); return }
                guard !self.moveInFlight else { return }
                if let targets = self.liveTargets() { self.live.update(targets: targets) }
                if !MenuBarScanner.overflowExpanded(leftOf: self.model.geometry.notchRect.minX) {
                    self.liveValid = false
                    self.model.isLive = false
                    t.invalidate()
                    Task { await self.live.stop() }
                }
            }
        }
    }

    private func scheduleRefresh() {
        refreshDebounce?.invalidate()
        refreshDebounce = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.model.axGranted, !self.model.isOpen, !self.activationInFlight else { return }
                Task { await self.refresh() }
            }
        }
    }

    private var lastFullScan = Date.distantPast
    private var lastLayout: MenuBarScanner.Layout?
    private var lastScan: [MenuBarItem] = []
    /// A follow-up scan after one that couldn't read every app's icons (seconds until it, doubling).
    private var retryScan: Task<Void, Never>?
    private var retryDelay: UInt64 = 1

    /// The notch's tile order: fixed, persisted, only changed by tucking/untucking. (macOS stacks
    /// hidden icons on top of each other, so their frames can't give a stable order.)
    private var tuckOrder: [String] = UserDefaults.standard.stringArray(forKey: "tuck.order") ?? []

    // MARK: Built-in system readings

    /// Which of Tuck's own reading tiles are in the notch (all four until the user hides some).
    private var enabledStats: [StatKind] {
        get {
            guard let raw = UserDefaults.standard.stringArray(forKey: "tuck.stats.enabled") else { return StatKind.allCases }
            return StatKind.allCases.filter { raw.contains($0.rawValue) }
        }
        set { UserDefaults.standard.set(newValue.map(\.rawValue), forKey: "tuck.stats.enabled") }
    }

    private var builtInItems: [MenuBarItem] { enabledStats.map(MenuBarItem.builtIn) }

    /// Tuck's tiles take the place of the Stats app's icons they replace (once).
    private func placeBuiltInsInOrder() {
        let missing = StatKind.allCases.map(\.itemID).filter { !tuckOrder.contains($0) }
        guard !missing.isEmpty else { return }
        let at = tuckOrder.firstIndex { $0.hasPrefix(StatKind.statsBundleID + "|") } ?? 0
        tuckOrder.insert(contentsOf: missing, at: at)
        UserDefaults.standard.set(tuckOrder, forKey: "tuck.order")
    }

    private func ordered(_ items: [MenuBarItem]) -> [MenuBarItem] {
        let known = Set(tuckOrder)
        let fresh = items.filter { !known.contains($0.id) }.sorted { ($0.frame.minX, $0.id) < ($1.frame.minX, $1.id) }
        if !fresh.isEmpty {
            tuckOrder += fresh.map(\.id)
            UserDefaults.standard.set(tuckOrder, forKey: "tuck.order")
        }
        let index = Dictionary(tuckOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return items.sorted { (index[$0.id] ?? .max) < (index[$1.id] ?? .max) }
    }

    /// Apps report their icons' new positions a moment after the bar re-lays out. Scan until two
    /// consecutive scans agree (or give up after ~0.6 s).
    private func settledScan() async -> [MenuBarItem] {
        var previous = await scan()
        for _ in 0..<5 {
            try? await Task.sleep(nanoseconds: 120_000_000)
            let next = await scan()
            if next.map(\.frame) == previous.map(\.frame) && next.map(\.id) == previous.map(\.id) { return next }
            previous = next
        }
        return previous
    }

    private func scan(full: Bool = false) async -> [MenuBarItem] {
        // Background-only processes can't own status items.
        let apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy != .prohibited || $0.localizedName == "MenuBarAgent" }
            .map { RunningAppInfo(pid: $0.processIdentifier, bundleID: $0.bundleIdentifier, name: $0.localizedName ?? $0.bundleIdentifier ?? "App") }
        let context = MenuBarScanner.Context(
            ownPID: ownPID, previousVisibility: lastVisibility, covered: notch.coveredAXRect,
            notch: model.geometry.hasNotch ? NSScreen.toAX(model.geometry.notchRect) : nil,
            previousItems: Dictionary(grouping: lastScan, by: \.pid))
        if full { lastFullScan = Date() }
        let (result, layout) = await Task.detached(priority: .userInitiated) {
            var context = context
            context.layout = MenuBarScanner.currentLayout()
            return (MenuBarScanner.scan(apps: apps, context: context, full: full), context.layout)
        }.value
        let items = result.items
        lastLayout = layout
        if result.complete {
            retryDelay = 1
        } else if retryScan == nil, retryDelay <= 16 {
            // MenuBarAgent or an app didn't answer (a busy Mac): the last known icons stand in, but
            // an icon never seen yet (right after launch) is missing until a scan gets through.
            // Five tries (1…16 s apart), then wait for the next scan anything else starts: an app
            // that never answers mustn't turn this into polling.
            let delay = retryDelay
            retryDelay *= 2
            retryScan = Task { [weak self] in
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                self.retryScan = nil
                dlog("scan: retrying after an incomplete scan")
                await self.refresh()
            }
        }
        for i in items { lastVisibility[i.id] = i.isVisible }
        // The Stats app's CPU / RAM / GPU / Sensors icons are replaced by Tuck's own tiles.
        let kept = items.filter { !$0.isReplacedByBuiltIn }
        lastScan = kept
        return kept
    }

    /// Items that belong in the notch: everything left of the divider (hidden by the system once
    /// the divider is fitted) plus anything else macOS couldn't fit.
    private func tucked(from all: [MenuBarItem]) -> [MenuBarItem] {
        guard let own = icon.frameAX else { return all.filter { !$0.isVisible } }
        let dividerShown = !MenuBarScanner.isStacked(own, notch: notchAX, chevron: lastLayout?.chevron)
        // Icons macOS never hides (the camera/mic indicator) stay in the bar even left of us.
        return all.filter {
            !$0.isVisible || (dividerShown && $0.frame.maxX <= own.minX + 1
                && !$0.isFixed)
        }
    }

    /// The visible icons right of `item` in the bar, nearest first (a few).
    private func followers(of item: MenuBarItem, in all: [MenuBarItem]) -> [String] {
        followers(of: item.id, order: visibleOrder(all, layout: lastLayout))
    }

    private func followers(of id: String, order: [String]) -> [String] {
        guard let i = order.firstIndex(of: id) else { return [] }
        return Array(order[(i + 1)...].prefix(8))
    }

    /// The icons drawn in the bar, left to right, in MenuBarAgent's exact current order (from its
    /// slots and their owners; apps' own reported frames lag behind a re-layout).
    /// `layout`: MenuBarAgent's layout read with `all` (the scan's), else read now.
    private func visibleOrder(_ all: [MenuBarItem], layout given: MenuBarScanner.Layout? = nil) -> [String] {
        guard let layout = given ?? MenuBarScanner.currentLayout(), let agent = MenuBarScanner.menuBarAgentPID else {
            return all.filter(\.isVisible).sorted { $0.frame.minX < $1.frame.minX }.map(\.id)
        }
        let notch = notchAX
        var byPID: [pid_t: [MenuBarItem]] = Dictionary(grouping: all.filter { $0.pid != agent }, by: \.pid)
            .mapValues { $0.sorted { $0.frame.minX < $1.frame.minX } }
        var order: [String] = []
        for (slot, owner) in zip(layout.slots, layout.owners).sorted(by: { $0.0.minX < $1.0.minX })
            where !MenuBarScanner.isStacked(slot, notch: notch, chevron: layout.chevron) {
            if owner.hasPrefix("id:") {
                let ident = String(owner.dropFirst(3))
                if let item = all.first(where: { $0.pid == agent && $0.axIdentifier == ident }) { order.append(item.id) }
            } else if owner.hasPrefix("pid:"), let pid = pid_t(owner.dropFirst(4)), var items = byPID[pid], !items.isEmpty {
                order.append(items.removeFirst().id)
                byPID[pid] = items
            }
        }
        return order
    }

    /// Where every visible icon was when the user started a ⌘-drag (of an icon, or of Tuck itself).
    private var userDrag: (followers: [String: [String]], at: Date)?

    @discardableResult
    private func refresh() async -> [MenuBarItem] {
        if model.isArranging { return await refreshArranging() }
        let all = await scan()
        // Choosing icons started while this scan ran (~1 s on a busy Mac): its list is showing
        // now, and this one would replace it with the notch's normal view.
        if model.isArranging { return model.items }
        let items = ordered(tucked(from: all) + builtInItems)
        if let drag = userDrag {
            if Date().timeIntervalSince(drag.at) > 60 { userDrag = nil }
            var h = homes, changed = false
            for item in items { if let f = drag.followers[item.id] { h[item.id] = f; changed = true; dlog("tucked by hand: \(item.displayName), home before \(f.first ?? "-")") } }
            if changed {
                homes = h
                userDrag?.followers = drag.followers.filter { id, _ in !items.contains { $0.id == id } }
            }
        }
        if items.map(\.id) != model.items.map(\.id) {
            dlog("tucked changed: \(model.items.map(\.displayName)) → \(items.map(\.displayName))")
            // Only membership changes are visible; animate them if the panel is showing.
            if model.isOpen {
                withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                    model.items = items
                }
                notch.growIfNeeded()
            } else {
                model.items = items
            }
        } else if items != model.items {
            model.items = items // frames/visibility only; no layout change
        }
        for item in items where model.glyphs[item.id] == nil {
            if let g = glyphStore.glyph(item.id) { model.glyphs[item.id] = g }
        }
        return items
    }

    private func apply(glyphs: [String: CGImage], persist: Bool) {
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        var all = model.glyphs // one publish per batch, not one per icon
        for (id, cg) in glyphs {
            let img = NSImage(glyph: cg, scale: scale)
            guard GlyphStore.plausible(img) else { continue }
            all[id] = img
            glyphStore.store(img, for: id, persist: persist)
        }
        model.glyphs = all
    }

    private func snapshot(_ items: [MenuBarItem]) async {
        guard LiveMenuBarStream.hasPermission, !items.isEmpty else { return }
        model.screenGranted = true
        let band = { (item: MenuBarItem) in Self.iconBand(item.frame.insetBy(dx: -3, dy: 0)) }
        let union = items.map(band).reduce(CGRect.null) { $0.union($1) }
        guard let strip = await SafeCapture.image(in: union) else { return }
        let sx = CGFloat(strip.width) / union.width, sy = CGFloat(strip.height) / union.height
        var out: [String: CGImage] = [:]
        for item in items {
            let r = band(item).offsetBy(dx: -union.minX, dy: -union.minY)
            let px = CGRect(x: r.minX * sx, y: r.minY * sy, width: r.width * sx, height: r.height * sy).integral
            if let crop = strip.cropping(to: px), let g = GlyphExtractor.extract(crop) { out[item.id] = g }
        }
        apply(glyphs: out, persist: true)
    }

    // MARK: Notch open / close

    /// Called synchronously before the open animation starts, so the size is final from frame one.
    private func prepareOpen() {
        model.screenGranted = LiveMenuBarStream.hasPermission
        // The overflow macOS draws left of the notch is covered by MenuBarFreeze, not by the panel.
        model.minOpenWidth = 0
    }

    private func notchWillOpen() {
        dlog("notch open")
        model.systemStats.start() // ~1 ms a second, only while open
        guard model.axGranted else { return }
        dismissalTimer?.invalidate()
        openGeneration += 1
        let gen = openGeneration
        model.screenGranted = LiveMenuBarStream.hasPermission
        // Icons Tuck draws itself (system readings) need no capture: if that's all that's tucked,
        // don't open macOS's overflow at all (no click on «).
        let goLive = liveEnabled && model.screenGranted && !model.isArranging && model.items.contains { $0.stat == nil }
            && MenuBarScanner.menuBarAgentPID != nil // needs macOS 27's overflow

        Task {
            let items = await refresh()
            guard goLive, !items.isEmpty, gen == openGeneration, model.isOpen else { return }
            // Expand the system overflow only once the panel has (nearly) finished growing over it.
            try? await Task.sleep(nanoseconds: 230_000_000)
            guard gen == openGeneration, model.isOpen else { return }
            guard await setSystemOverflow(expanded: true) else { return }
            try? await Task.sleep(nanoseconds: 160_000_000)
            guard gen == openGeneration, model.isOpen else { return }

            // Make sure everything macOS just drew left of the notch is covered: by the frozen
            // image of the bar, or failing that (no capture), by a wider panel.
            if !freeze.isShown, let agent = MenuBarScanner.menuBarAgentPID {
                let notchMinX = model.geometry.notchRect.minX
                let leftmost = MenuBarScanner.menuBarAgentSlots(pid: agent).filter { $0.maxX <= notchMinX + 1 }.map(\.minX).min()
                if let leftmost {
                    let needed = 2 * (model.geometry.screenFrame.midX - leftmost) + 32
                    if needed > model.openSize.width {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) { model.minOpenWidth = needed }
                        notch.growIfNeeded()
                    }
                }
            }

            let notchMinX = model.geometry.notchRect.minX
            let tuckedIDs = Set(model.items.map(\.id))
            let fresh = await scan().filter { tuckedIDs.contains($0.id) && $0.stat == nil }
            let drawn = fresh.filter { $0.frame.maxX <= notchMinX + 1 && $0.frame.minX >= model.geometry.screenFrame.minX }
            guard gen == openGeneration, model.isOpen else { return }
            // Which item is which slot: MenuBarAgent's own icons by identifier; an app's icons
            // (Stats has four) in the left-to-right order they're drawn in now.
            liveSlotOrder = Dictionary(grouping: drawn.sorted { $0.frame.minX < $1.frame.minX }, by: slotOwnerKey).mapValues { $0.map(\.id) }
            let targets = liveTargets() ?? drawn.map { LiveMenuBarStream.Target(id: $0.id, frame: Self.iconBand($0.frame)) }
            let leftmost = targets.map(\.frame.minX).min() ?? notchAX.minX
            let region = CGRect(x: max(0, leftmost - 160), y: 0, width: notchAX.minX - max(0, leftmost - 160), height: icon.frameAX?.height ?? 39)
            await live.start(targets: targets, region: region, fps: 10)
            model.isLive = !targets.isEmpty
            if gen != openGeneration || !model.isOpen { await live.stop(); model.isLive = false }
            else { startLiveGuard() }
        }
    }

    private func notchDidClose() {
        dlog("notch close (activationInFlight=\(activationInFlight))")
        model.systemStats.stop()
        model.statDetail = nil
        liveGuard?.invalidate()
        model.isLive = false
        openGeneration += 1
        let wasArranging = model.isArranging
        if wasArranging { endArranging() }
        Task {
            await live.stop()
            // Persist the latest live frames so the next launch starts with fresh icons.
            for item in model.items { if let g = model.glyphs[item.id] { glyphStore.store(g, for: item.id, persist: true) } }
            if !activationInFlight { _ = await setSystemOverflow(expanded: false) }
            try? await Task.sleep(nanoseconds: 350_000_000)
            if wasArranging && !model.isOpen {
                // Cache how the icons that stay in the menu bar look, for when they're tucked later.
                let all = await scan()
                await snapshot(all.filter(\.isVisible))
            }
            if !model.isOpen && !activationInFlight { await fitDivider() }
            // Occasionally re-check apps that had no menu bar icons (some add one later).
            if Date().timeIntervalSince(lastFullScan) > 30 {
                try? await Task.sleep(nanoseconds: 600_000_000)
                if !model.isOpen { _ = await scan(full: true) }
            }
        }
    }

    /// Expands/collapses macOS 27's own menu bar overflow, which draws hidden icons left of the
    /// notch — under our open panel — where we can capture them live. The system control has no
    /// accessibility action and ignores events posted to its process, so this is a real click
    /// with the cursor put straight back.
    @discardableResult
    private func setSystemOverflow(expanded: Bool) async -> Bool {
        let notchMinX = model.geometry.notchRect.minX
        let isExpanded = MenuBarScanner.overflowExpanded(leftOf: notchMinX)
        if isExpanded == expanded { if !expanded { freeze.thaw() }; return true }
        guard let button = MenuBarScanner.overflowButton() else { dlog("overflow: no button"); return false }
        // Keep the bar left of the notch looking as it is while the hidden icons are drawn there.
        if expanded, !freeze.isShown, let screen = NSScreen.screens.first(where: { $0.frame.contains(model.geometry.notchRect) }) {
            let screenAX = NSScreen.toAX(screen.frame)
            let area = CGRect(x: screenAX.minX, y: screenAX.minY, width: notchAX.minX - screenAX.minX, height: icon.frameAX?.height ?? 39)
            if !(await freeze.freeze(area, on: screen)) { dlog("overflow: couldn't freeze the bar") }
        }
        defer { if !expanded { freeze.thaw() } }
        dlog("overflow click → expanded=\(expanded) at \(button) cursor=\(String(describing: CGEvent(source: nil)?.location)) flags=\(CGEventSource.flagsState(.combinedSessionState).rawValue)")
        // macOS applies "let clicks through the panel" asynchronously and can't be asked whether it
        // has: so check the outcome, and if the click was caught (e.g. by the panel, under load),
        // try once more with a longer wait.
        for (attempt, settle) in [(1, UInt64(50_000_000)), (2, UInt64(250_000_000))] {
            await withPointerHeld(settle: settle) {
                MenuBarScanner.quickClick(at: CGPoint(x: button.midX, y: button.midY))
                try? await Task.sleep(nanoseconds: 30_000_000)
            }
            if await waitForOverflow(expanded: expanded) { return true }
            dlog("overflow: click didn't take (attempt \(attempt), still expanded=\(!expanded))")
            // Late but done is fine; otherwise click again.
            if MenuBarScanner.overflowExpanded(leftOf: notchMinX) == expanded { return true }
        }
        return false
    }

    // MARK: Clicking a tucked icon

    private func activate(_ item: MenuBarItem, rightClick: Bool) {
        dlog("activate \(item.displayName) right=\(rightClick)")
        if let kind = item.stat {
            showDetail(kind)
            return
        }
        // Pressing works even for items the system has hidden in its overflow: the menu opens
        // where the item would sit, right beside the notch. If live mode expanded the overflow,
        // keep it expanded until the menu is dismissed so the item doesn't vanish under it.
        let keepRevealed = MenuBarScanner.overflowExpanded(leftOf: model.geometry.notchRect.minX)
        activationInFlight = keepRevealed
        freeze.thaw() // the item shows for real beside its menu
        notch.close()
        Task {
            try? await Task.sleep(nanoseconds: 90_000_000) // let the notch get out of the way
            var fresh = await scan().first { $0.id == item.id } ?? item
            var revealed = keepRevealed
            if MenuBarScanner.menuBarAgentPID == nil, !fresh.isVisible {
                if let shown = await revealForPress(item) { fresh = shown }
                revealed = true // either way, watchForDismissal re-fits the divider afterwards
            }
            let pid = fresh.pid
            await Task.detached {
                if rightClick, AX.actions(fresh.element).contains(kAXShowMenuAction as String) {
                    AXUIElementSetMessagingTimeout(fresh.element, 0.3)
                    _ = AXUIElementPerformAction(fresh.element, kAXShowMenuAction as CFString)
                } else {
                    _ = MenuBarScanner.press(fresh)
                }
            }.value
            if revealed { watchForDismissal(pid: pid) }
        }
    }

    /// macOS 26 and earlier: a hidden icon isn't drawn anywhere, so pressing it opens its menu
    /// off screen or not at all. Narrow the divider until macOS draws the icon again, and hand back
    /// the item where it is now. The divider is re-fitted once its menu is dismissed
    /// (`watchForDismissal`).
    private func revealForPress(_ item: MenuBarItem) async -> MenuBarItem? {
        activationInFlight = true // no fit meanwhile
        icon.reveal()
        for _ in 0..<12 {
            try? await Task.sleep(nanoseconds: 80_000_000)
            if let shown = await scan().first(where: { $0.id == item.id }), shown.isVisible {
                dlog("activate: \(item.displayName) shown at \(shown.frame) with the divider narrowed")
                return shown
            }
        }
        dlog("activate: \(item.displayName) not drawn even with the divider narrowed")
        return nil
    }

    private func showDetail(_ kind: StatKind?) {
        // One update: changing the hover first and the detail inside withAnimation right after
        // sometimes left the panel's root view (its size) un-redrawn while the content switched.
        withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) {
            model.hoveredID = nil
            model.statDetail = kind
        }
        if model.isOpen { notch.growIfNeeded() }
    }

    private func openActivityMonitor() {
        notch.close()
        let url = URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    private func showStatusMenu() {
        notch.close()
        icon.item.menu = statusMenu
        icon.item.button?.performClick(nil)
        icon.item.menu = nil
    }

    /// Re-tucks once the item's menu / popover is gone.
    private func watchForDismissal(pid: pid_t) {
        dismissalTimer?.invalidate()
        let started = Date()
        var calm = 0
        dismissalTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else { t.invalidate(); return }
                let elapsed = Date().timeIntervalSince(started)
                if self.model.isOpen || self.model.isArranging { t.invalidate(); self.activationInFlight = false; return }
                guard elapsed > 1.0 else { return }
                let busy = Self.menuOrPopoverOpen(pid: pid) || self.pointerInMenuBar()
                calm = busy ? 0 : calm + 1
                if calm >= 2 || elapsed > 120 {
                    t.invalidate()
                    self.activationInFlight = false
                    Task {
                        await self.setSystemOverflow(expanded: false)
                        try? await Task.sleep(nanoseconds: 300_000_000)
                        await self.fitDivider()
                    }
                }
            }
        }
    }

    private func pointerInMenuBar() -> Bool {
        let p = NSEvent.mouseLocation, f = model.geometry.screenFrame
        return p.y >= f.maxY - model.geometry.notchSize.height - 2 && f.contains(CGPoint(x: p.x, y: f.midY))
    }

    nonisolated private static func menuOrPopoverOpen(pid: pid_t) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return false }
        let popUpLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
        for w in list {
            let layer = w[kCGWindowLayer as String] as? Int ?? 0
            let owner = w[kCGWindowOwnerPID as String] as? pid_t ?? 0
            if layer == popUpLevel { return true }
            if owner == pid, layer > 0 {
                let b = w[kCGWindowBounds as String] as? [String: CGFloat] ?? [:]
                if (b["Height"] ?? 0) > 40 { return true } // a popover/panel, not the status item itself
            }
        }
        return false
    }

    // MARK: Arranging (picking which icons live in the notch)

    /// Arranging happens inside the open notch: it lists the tucked icons (exactly as the normal
    /// notch shows them) followed by the ones still in the menu bar, dimmed. The menu bar itself is
    /// left alone; only clicking an icon moves that one icon across the divider (a ⌘-drag, done
    /// for you), after which the divider is re-fitted right away.
    private var arrangeBusy = false
    /// Where each tucked icon came from: the id of the icon that was on its right.
    /// For each tucked icon: the icons that were on its right, nearest first. Untucking puts it
    /// left of the first of those still in the bar, so a batch comes back in its original order
    /// whatever order it's untucked in.
    private var homes: [String: [String]] {
        get {
            let raw = UserDefaults.standard.dictionary(forKey: "tuck.homes") ?? [:]
            return raw.compactMapValues { ($0 as? [String]) ?? ($0 as? String).map { [$0] } }
        }
        set { UserDefaults.standard.set(newValue, forKey: "tuck.homes") }
    }

    private func toggleArranging() {
        if model.isArranging { notch.close(); return } // closing ends arranging and re-fits
        model.isArranging = true
        icon.isArranging = true
        liveGuard?.invalidate()
        // Show the full list right away from the last scan; the rescan below only corrects it.
        if let (items, tuckedIDs) = arrangeList(from: lastScan) {
            withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                model.tuckedIDs = intended(tuckedIDs)
                model.items = items
            }
            for item in items where model.glyphs[item.id] == nil {
                if let g = glyphStore.glyph(item.id) { model.glyphs[item.id] = g }
            }
            if model.isOpen { notch.growIfNeeded() }
        }
        if !model.isOpen { notch.open() }
        openGeneration += 1
        let gen = openGeneration
        dlog("arrange: start (gen \(gen), open=\(model.isOpen))")
        Task {
            await live.stop()
            model.isLive = false
            // (Opening the notch bumps openGeneration too, so only arranging ending matters here.)
            guard model.isArranging, model.isOpen else { dlog("arrange: start superseded"); return }
            let items = await refreshArranging()
            dlog("arrange: showing \(items.count) icons, \(model.tuckedIDs.count) tucked")
            if model.isArranging { keepSnapshotting(true); standByForMoves(true) }
        }
    }

    private func endArranging() {
        // Queued choices still run (see perform): ending the session doesn't cancel them.
        keepSnapshotting(false)
        if !arrangeBusy { standByForMoves(false) }
        model.isArranging = false
        icon.isArranging = false
        model.tuckedIDs = []
    }

    /// The arranging list: tucked icons (in the notch's order), then the menu bar's, left to right.
    private func arrangeList(from all: [MenuBarItem]) -> (items: [MenuBarItem], tucked: Set<String>)? {
        guard let own = icon.frameAX else { return nil }
        let tucked = ordered(tucked(from: all) + builtInItems)
        let tuckedIDs = Set(tucked.map(\.id))
        // Tuck's own reading tiles that are hidden come last; clicking one shows it again.
        let hiddenStats = StatKind.allCases.filter { !enabledStats.contains($0) }.map(MenuBarItem.builtIn)
        // Built-ins macOS won't move (Clock, Control Center, the camera/mic indicator) can't live
        // in the notch: not offered.
        let inBar = all.filter { $0.isVisible && !tuckedIDs.contains($0.id) && $0.frame.minX >= own.maxX - 1 && !$0.isFixed }
            .sorted { $0.frame.minX < $1.frame.minX }
        return (tucked + inBar + hiddenStats, tuckedIDs)
    }

    @discardableResult
    private func refreshArranging() async -> [MenuBarItem] {
        let epoch = moveEpoch
        let all = await settledScan()
        // A move finished while scanning: this picture of the bar is out of date.
        guard epoch == moveEpoch, model.isArranging, let (items, scanned) = arrangeList(from: all) else { return model.items }
        let tuckedIDs = intended(scanned)
        if items.map(\.id) != model.items.map(\.id) || tuckedIDs != model.tuckedIDs {
            withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                model.tuckedIDs = tuckedIDs
                model.items = items
            }
            notch.growIfNeeded()
        } else {
            model.items = items
        }
        for item in items where model.glyphs[item.id] == nil {
            if let g = glyphStore.glyph(item.id) { model.glyphs[item.id] = g }
        }
        return items
    }

    /// Moves an icon to the other side of the divider. Clicks made while a move is running are
    /// queued (the tile flips right away); clicking a queued icon again cancels it.
    private var pendingToggles: [(item: MenuBarItem, tuck: Bool)] = []

    private func toggleTuck(_ item: MenuBarItem) {
        guard model.isArranging, model.isOpen else { return }
        if item.isFixed {
            dlog("arrange: \(item.displayName) can't be moved (macOS keeps it in place)")
            NSSound.beep()
            return
        }
        let wantTucked = !model.tuckedIDs.contains(item.id)
        // Optimistic UI: flip it, and move it to where it will end up, right away (in one
        // animation); the rescan after the move then finds the list already right.
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            if wantTucked { model.tuckedIDs.insert(item.id) } else { model.tuckedIDs.remove(item.id) }
            if item.stat == nil { model.items = predictedList(moving: item, tucked: wantTucked) }
        }
        if let kind = item.stat {
            // Tuck's own tile: nothing to move in the menu bar, just show or hide it.
            var enabled = enabledStats
            if wantTucked { if !enabled.contains(kind) { enabled.append(kind) } } else { enabled.removeAll { $0 == kind } }
            enabledStats = enabled
            dlog("arrange: \(kind.title) tile \(wantTucked ? "shown" : "hidden")")
            return
        }
        if let i = pendingToggles.firstIndex(where: { $0.item.id == item.id }) {
            pendingToggles.remove(at: i) // clicked again before it ran: never mind
            dlog("arrange: \(item.displayName) cancelled")
            return
        }
        if arrangeBusy || moveInFlight {
            pendingToggles.append((item, wantTucked))
            dlog("arrange: \(item.displayName) queued")
            return
        }
        perform(item, tuck: wantTucked)
    }

    /// The arranging list once `item` has moved: a tucked icon joins the end of the notch's icons
    /// (see `ordered`); an untucked one goes back before the icon it used to sit next to, or
    /// first in the bar (see `untuckTarget`).
    private func predictedList(moving item: MenuBarItem, tucked: Bool) -> [MenuBarItem] {
        let rest = model.items.filter { $0.id != item.id }
        let ids = model.tuckedIDs
        var inNotch = rest.filter { ids.contains($0.id) }
        var inBar = rest.filter { !ids.contains($0.id) && $0.stat == nil }
        let hiddenStats = rest.filter { !ids.contains($0.id) && $0.stat != nil }
        if tucked {
            inNotch.append(item)
        } else {
            let home = (homes[item.id] ?? []).lazy.compactMap { id in inBar.firstIndex { $0.id == id } }.first
            inBar.insert(item, at: home ?? 0)
        }
        return inNotch + inBar + hiddenStats
    }

    /// The move running now, if any: its tile shows the side it's going to.
    private var inFlight: (id: String, tuck: Bool)?
    /// Bumped whenever a move finishes: a rescan that started before it is stale.
    private var moveEpoch = 0

    /// Every click you make in Choose Icons is carried out, in order, even if you press Done or
    /// close the notch first: a move you asked for is never silently dropped.
    private func perform(_ item: MenuBarItem, tuck wantTucked: Bool) {
        if !wantTucked {
            tuckOrder.removeAll { $0 == item.id }
            UserDefaults.standard.set(tuckOrder, forKey: "tuck.order")
        }
        arrangeBusy = true
        inFlight = (item.id, wantTucked)
        Task {
            if wantTucked { await tuck(item) } else { await untuck(item) }
            inFlight = nil
            moveEpoch += 1
            if !pendingToggles.isEmpty {
                let next = pendingToggles.removeFirst()
                perform(next.item, tuck: next.tuck)
                return
            }
            arrangeBusy = false
            if model.isArranging {
                await refreshArranging()
                snapshotBar() // the bar has settled: ready for the next click
            } else {
                standByForMoves(false)
            }
            if !model.isArranging && !model.isOpen {
                // The notch closed while moves were still running: settle the bar now.
                await fitDivider()
            }
        }
    }

    /// What the tiles should show: where icons are, with moves still running or queued applied.
    private func intended(_ tucked: Set<String>) -> Set<String> {
        var t = tucked
        for (id, tuck) in ([inFlight].compactMap { $0 } + pendingToggles.map { ($0.item.id, $0.tuck) }) {
            if tuck { t.insert(id) } else { t.remove(id) }
        }
        return t
    }

    /// A visible icon right of the divider → dropped just left of it. macOS then has no room for
    /// it and hides it; the divider grows into the space it left.
    private func tuck(_ item: MenuBarItem) async {
        // The icon will sit left of the divider until the divider grows over it: covered.
        let previewed = await coverDeadZone()
        defer { endMovePreview() }
        // Where it is now, from MenuBarAgent's layout (one quick query; a full scan asks every
        // app, which takes ~1 s on a busy Mac).
        guard let own = icon.frameAX else { return }
        var layout = await readLayout()
        var source = layout.flatMap { drawnSlot(of: item, in: $0) }.flatMap { $0.minX >= own.maxX - 1 ? $0 : nil }
        if source == nil {
            // Not found that way (e.g. an app with several icons): the slow, sure way.
            let all = await settledScan()
            source = all.first { $0.id == item.id && $0.isVisible && $0.frame.minX >= own.maxX - 1 }?.frame
            layout = lastLayout
        }
        guard let source else { dlog("arrange: can't tuck \(item.displayName)"); return }
        // Remember its place (the icons on its right), so untucking puts it back there.
        homes[item.id] = followers(of: item.id, order: visibleOrder(lastScan, layout: layout))
        dlog("arrange: tuck \(item.displayName) from \(source) to \(own.minX + 4) (home: before \(homes[item.id]?.first ?? "-"), previewed: \(previewed))")
        await move(from: CGPoint(x: source.midX, y: 15), to: CGPoint(x: own.minX + 4, y: 15))
        try? await Task.sleep(nanoseconds: 150_000_000)
        var result = await icon.fit(notch: notchAX)
        // Under load macOS can drop the icon short of the divider (still in the bar): once more,
        // slower. Still frozen, so this doesn't show.
        if let ownNow = icon.frameAX, let l = await readLayout(),
           let missed = drawnSlot(of: item, in: l), missed.minX >= ownNow.maxX - 1 {
            dlog("arrange: \(item.displayName) still in the bar at \(missed); retrying slower")
            await move(from: CGPoint(x: missed.midX, y: 15), to: CGPoint(x: ownNow.minX + 4, y: 15), slow: true)
            try? await Task.sleep(nanoseconds: 250_000_000)
            result = await icon.fit(notch: notchAX)
        }
        dlog("arrange: refit \(result) length=\(icon.item.length)")
    }

    /// MenuBarAgent's layout, read off the main thread: one Accessibility query of one process.
    private func readLayout() async -> MenuBarScanner.Layout? {
        let t0 = Date()
        let l = await Task.detached(priority: .userInitiated) { MenuBarScanner.currentLayout() }.value
        if let l { lastLayout = l }
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        if ms > 150 { dlog("layout read slow: \(ms) ms") }
        return l
    }


    /// The layout owner string of `item`'s slot (see MenuBarScanner.currentLayout).
    private static func slotOwner(_ item: MenuBarItem) -> String {
        let agentPrefix = "com.apple.MenuBarAgent|"
        if item.id.hasPrefix(agentPrefix) { return "id:" + (item.axIdentifier ?? String(item.id.dropFirst(agentPrefix.count))) }
        return "pid:\(item.pid)"
    }

    /// The slots macOS draws in the bar (not stacked under «), left to right.
    private func drawnSlots(_ layout: MenuBarScanner.Layout) -> [CGRect] {
        layout.slots.filter { !MenuBarScanner.isStacked($0, notch: notchAX, chevron: layout.chevron) }.sorted { $0.minX < $1.minX }
    }

    /// Where macOS draws `item` now (nil if hidden). An app with several icons: the one nearest
    /// where it was last seen.
    private func drawnSlot(of item: MenuBarItem, in layout: MenuBarScanner.Layout) -> CGRect? {
        let owner = Self.slotOwner(item)
        let rects = zip(layout.slots, layout.owners).filter { $0.1 == owner }.map(\.0)
            .filter { !MenuBarScanner.isStacked($0, notch: notchAX, chevron: layout.chevron) }
        guard rects.count > 1 else { return rects.first }
        return rects.min { abs($0.midX - item.frame.midX) < abs($1.midX - item.frame.midX) }
    }


    /// Covers the empty stretch of bar left of Tuck's divider glyph with a still picture of it
    /// (the panel and « cover included), from the notch to just before the glyph. That's where
    /// hidden icons flash in while the divider is narrowed (untucking) and where a tucked icon sits
    /// until the divider grows over it. It's plain empty bar, so the picture looks exactly like the
    /// real thing; everything right of it stays live, and the move shows as macOS's own animation.
    private func coverDeadZone() async -> Bool {
        guard let own = icon.frameAX else { return false }
        let maxX = own.maxX - 30 // the divider draws its glyph in its last ~24 pt
        guard maxX - visibleBarMinX > 8 else { return false }
        raiseForMove()
        return await freezeBar(from: visibleBarMinX, to: maxX)
    }

    private func raiseForMove() {
        freeze.raise(true)
    }

    /// Where the still image starts: right of the notch, or of a Live Activity pill there (it keeps
    /// animating, so it stays live). Where the open panel covers the bar, the picture shows the
    /// panel itself (captures are unfiltered), so the two line up exactly.
    private var visibleBarMinX: CGFloat {
        let notch = notchAX
        let pills = (lastLayout?.liveActivities ?? []).filter { $0.minX >= notch.maxX - 1 && $0.minX < notch.maxX + 120 }
        return max(notch.maxX, (pills.map(\.maxX).max() ?? 0) + 4)
    }

    /// While choosing icons the still-image window waits on screen (see MenuBarFreeze.standBy).
    private func standByForMoves(_ on: Bool) {
        guard on, let own = icon.frameAX,
              let screen = NSScreen.screens.first(where: { $0.frame.contains(model.geometry.notchRect) }) else {
            freeze.standBy(over: nil); return
        }
        let screenAX = NSScreen.toAX(screen.frame)
        let minX = visibleBarMinX
        freeze.standBy(over: CGRect(x: minX, y: own.minY, width: screenAX.maxX - minX, height: own.height))
    }

    /// The move is done: the real bar fades in under the preview (which shows the same).
    private func endMovePreview() {
        freeze.thaw(fade: true)
        freeze.dropSnapshot() // the bar changed; the timer takes a new picture once moves are done
    }

    /// Lays a still image over the menu bar from `minX` to `maxX` (AX; default: the screen's
    /// right edge).
    private func freezeBar(from minX: CGFloat, to maxX: CGFloat? = nil) async -> Bool {
        guard let own = icon.frameAX,
              let screen = NSScreen.screens.first(where: { $0.frame.contains(model.geometry.notchRect) }) else { return false }
        let screenAX = NSScreen.toAX(screen.frame)
        let right = min(maxX ?? screenAX.maxX, screenAX.maxX)
        guard right > minX else { return false }
        // The picture taken ahead of time if it's recent: the bar answers the click at once.
        return await freeze.freeze(CGRect(x: minX, y: own.minY, width: right - minX, height: own.height), on: screen,
                                   recentEnough: 2.5)
    }

    /// While choosing icons, keep a fresh picture of the bar right of the notch (every 2 s, and
    /// after each move) for `freezeBar`.
    private var snapshotTimer: Timer?

    private func snapshotBar() {
        guard model.isArranging, !arrangeBusy, !moveInFlight, let own = icon.frameAX,
              let screen = NSScreen.screens.first(where: { $0.frame.contains(model.geometry.notchRect) }) else { return }
        let screenAX = NSScreen.toAX(screen.frame)
        let minX = visibleBarMinX
        let area = CGRect(x: minX, y: own.minY, width: screenAX.maxX - minX, height: own.height)
        Task { await freeze.takeSnapshot(area, on: screen) }
    }

    private func keepSnapshotting(_ on: Bool) {
        snapshotTimer?.invalidate()
        snapshotTimer = nil
        guard on else { freeze.dropSnapshot(); return }
        snapshotBar()
        let t = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.snapshotBar() }
        }
        t.tolerance = 0.3
        snapshotTimer = t
    }

    /// Where an untucked icon goes: back before the icon it used to sit next to if that one is
    /// still in the bar, otherwise just right of the divider. Returns the slot to drop it before.
    private func untuckTarget(_ item: MenuBarItem, layout: MenuBarScanner.Layout, own: CGRect) -> CGRect? {
        let inBar = drawnSlots(layout).filter { $0.minX >= own.maxX - 1 }
        guard let first = inBar.first else { return nil }
        for id in homes[item.id] ?? [] {
            guard let home = lastScan.first(where: { $0.id == id }), let slot = drawnSlot(of: home, in: layout),
                  slot.minX >= own.maxX - 1 else { continue }
            return slot
        }
        return first
    }

    /// A hidden icon → dropped just right of the divider. It has to be drawn to be dragged.
    private func untuck(_ item: MenuBarItem) async {
        // The hidden icons that show while the divider is narrowed stay covered (coverDeadZone).
        let previewed = await coverDeadZone()
        if MenuBarScanner.menuBarAgentPID == nil {
            await untuckWithoutAgent(item)
            endMovePreview()
            return
        }
        if await untuckInBar(item, previewed: previewed) { return }
        endMovePreview() // the long way expands macOS's overflow, which uses the still-image window itself
        await untuckViaOverflow(item)
    }

    /// The short way. Hidden icons are only hidden because the divider takes their room, and
    /// macOS shows them again right-to-left as room appears (docs/macos27-menubar.md §3). So:
    /// hold a still image over the bar, narrow the divider until the icon is drawn just left of
    /// it, ⌘-drag it over the divider (a short hop), re-fit, and let go of the image. No clicks on
    /// «, one short pointer hold, and the bar never visibly changes except for the result.
    private func untuckInBar(_ item: MenuBarItem, previewed: Bool) async -> Bool {
        let notch = notchAX
        guard icon.frameAX != nil else { return false }
        icon.reveal()
        // Wait until macOS draws it left of the (narrowed) divider: MenuBarAgent's layout only.
        var found: (from: CGRect, to: CGRect)?
        for _ in 0..<16 {
            try? await Task.sleep(nanoseconds: 60_000_000)
            guard let own = icon.frameAX, let l = await readLayout() else { continue }
            if let from = drawnSlot(of: item, in: l), from.maxX <= own.minX + 1, let to = untuckTarget(item, layout: l, own: own) {
                found = (from, to)
                break
            }
        }
        guard let found else {
            dlog("arrange: \(item.displayName) not drawn with the divider narrowed; via the overflow instead")
            _ = await icon.fit(notch: notch)
            return false
        }
        dlog("arrange: untuck \(item.displayName) in the bar from \(found.from) to \(found.to.minX + 4) (previewed: \(previewed))")
        await move(from: CGPoint(x: found.from.midX, y: 15), to: CGPoint(x: found.to.minX + 4, y: 15))
        try? await Task.sleep(nanoseconds: 150_000_000)
        // Under load macOS can drop it short (still left of the divider): once more, slower,
        // before the long way. Still under the preview, so it doesn't show.
        if let own = icon.frameAX, let l = await readLayout(), let missed = drawnSlot(of: item, in: l), missed.maxX <= own.minX + 1,
           let to = untuckTarget(item, layout: l, own: own) {
            dlog("arrange: \(item.displayName) still left of the divider; retrying slower")
            await move(from: CGPoint(x: missed.midX, y: 15), to: CGPoint(x: to.minX + 4, y: 15), slow: true)
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        let result = await icon.fit(notch: notch)
        let landed = await readLayout().flatMap { l in drawnSlot(of: item, in: l).map { $0.minX >= (icon.frameAX?.maxX ?? 0) - 1 } } ?? false
        if landed { endMovePreview() } // the result is in place
        dlog("arrange: refit \(result) length=\(icon.item.length), \(item.displayName) \(landed ? "in the bar" : "NOT moved")")
        return landed
    }

    /// macOS 26 and earlier: no MenuBarAgent layout and no overflow. Narrow the divider, find the
    /// icon drawn on its left by scanning, ⌘-drag it just right of the divider (before the icon
    /// it used to sit in front of, if that's in the bar), re-fit.
    private func untuckWithoutAgent(_ item: MenuBarItem) async {
        icon.reveal()
        var all: [MenuBarItem] = []
        var found: MenuBarItem?
        for _ in 0..<12 {
            try? await Task.sleep(nanoseconds: 80_000_000)
            all = await scan()
            if let f = all.first(where: { $0.id == item.id }), f.isVisible, let own = icon.frameAX, f.frame.maxX <= own.minX + 1 {
                found = f
                break
            }
        }
        guard let found, let own = icon.frameAX else {
            dlog("arrange: can't untuck \(item.displayName) (not drawn with the divider narrowed)")
            _ = await icon.fit(notch: notchAX)
            return
        }
        let inBar = all.filter { $0.isVisible && $0.frame.minX >= own.maxX - 1 }.sorted { $0.frame.minX < $1.frame.minX }
        let home = (homes[item.id] ?? []).lazy.compactMap { id in inBar.first { $0.id == id } }.first
        if let target = home ?? inBar.first {
            dlog("arrange: untuck \(item.displayName) from \(found.frame) to \(target.frame.minX + 4) (no MenuBarAgent)")
            await move(from: CGPoint(x: found.frame.midX, y: 15), to: CGPoint(x: target.frame.minX + 4, y: 15))
            try? await Task.sleep(nanoseconds: 250_000_000)
        } else {
            dlog("arrange: can't untuck \(item.displayName) (nothing in the bar right of the divider)")
        }
        let result = await icon.fit(notch: notchAX)
        dlog("arrange: refit \(result) length=\(icon.item.length)")
    }

    /// The long way, when the icon doesn't come back even with the divider narrowed (too many
    /// hidden icons): expand macOS's overflow so it's drawn left of the notch, and drag it across.
    private func untuckViaOverflow(_ item: MenuBarItem) async {
        icon.shrink(by: item.frame.width + 14 + 4)
        try? await Task.sleep(nanoseconds: 200_000_000)
        let notchMinX = model.geometry.notchRect.minX
        let screen = NSScreen.toAX(model.geometry.screenFrame)
        // It can only be dragged while it's drawn: in macOS's expanded overflow (left of the notch)
        // or in the bar. A hidden icon's frame is its stacked spot under the « button.
        func drawn(_ i: MenuBarItem) -> Bool {
            i.isVisible || (i.frame.maxX <= notchMinX + 1 && i.frame.minX >= screen.minX)
        }
        var all: [MenuBarItem] = []
        var found: MenuBarItem?
        for attempt in 0..<3 {
            if !MenuBarScanner.overflowExpanded(leftOf: notchMinX) {
                await setSystemOverflow(expanded: true)
            }
            all = await settledScan()
            if let f = all.first(where: { $0.id == item.id }), drawn(f) { found = f; break }
            dlog("arrange: \(item.displayName) isn't drawn yet (attempt \(attempt + 1))")
        }
        let layout = await Task.detached { MenuBarScanner.currentLayout() }.value
        if let fresh = found, let own = icon.frameAX,
           let layout, let right = untuckTarget(item, layout: layout, own: own) {
            dlog("arrange: untuck \(fresh.displayName) from \(fresh.frame) to \(right.minX + 4)")
            await move(from: CGPoint(x: fresh.frame.midX, y: 15), to: CGPoint(x: right.minX + 4, y: 15))
            try? await Task.sleep(nanoseconds: 250_000_000)
        } else {
            dlog("arrange: can't untuck \(item.displayName)")
        }
        if MenuBarScanner.overflowExpanded(leftOf: notchMinX) {
            await setSystemOverflow(expanded: false)
        }
        let result = await icon.fit(notch: notchAX)
        dlog("arrange: refit \(result) length=\(icon.item.length)")
    }

    /// Waits (briefly) until macOS's overflow really is expanded/collapsed: it reacts to the click
    /// a moment later, and acting on the old state drags the wrong thing.
    @discardableResult
    private func waitForOverflow(expanded: Bool) async -> Bool {
        let notchMinX = model.geometry.notchRect.minX
        var reached = false
        for _ in 0..<20 {
            if MenuBarScanner.overflowExpanded(leftOf: notchMinX) == expanded { reached = true; break }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        try? await Task.sleep(nanoseconds: 80_000_000) // and let the frames settle
        return reached
    }

    // MARK: Status menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let header = NSMenuItem(title: model.items.isEmpty ? "Nothing tucked" : "\(model.items.count) icons tucked in the notch", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())
        menu.addItem(item("Open Notch", #selector(menuOpenNotch)))
        let arrange = item(model.isArranging ? "Done Choosing" : "Choose Icons…", #selector(menuArrange))
        menu.addItem(arrange)
        menu.addItem(.separator())
        // Live Icons and the « cover work with macOS 27's overflow; earlier systems have neither.
        let hasOverflow = MenuBarScanner.menuBarAgentPID != nil
        if hasOverflow {
            let liveItem = item("Live Icons (briefly moves the pointer on open)", #selector(menuToggleLive))
            liveItem.state = liveEnabled && LiveMenuBarStream.hasPermission ? .on : .off
            menu.addItem(liveItem)
        }
        let colors = NSMenuItem(title: "Icon Colours", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for c in IconColor.allCases {
            let i = item(c.title, #selector(menuToggleColor(_:)))
            i.representedObject = c.rawValue
            i.state = model.iconColors.contains(c) ? .on : .off
            i.image = NSImage(size: NSSize(width: 10, height: 10), flipped: false) { r in
                c.nsColor.setFill(); NSBezierPath(ovalIn: r).fill(); return true
            }
            sub.addItem(i)
        }
        sub.addItem(.separator())
        sub.addItem(item("Status Colours Only (default)", #selector(menuDefaultColors)))
        sub.addItem(item("All White", #selector(menuNoColors)))
        colors.submenu = sub
        menu.addItem(colors)
        if hasOverflow {
            let hideChevron = item("Hide macOS’s « Button", #selector(menuToggleChevron))
            hideChevron.state = cover.isEnabled ? .on : .off
            menu.addItem(hideChevron)
        }
        let background = item("Record Stats in Background", #selector(menuToggleBackgroundStats))
        background.state = model.systemStats.recordsInBackground ? .on : .off
        background.toolTip = "While the notch is closed, keep sampling CPU, memory, GPU and temperature every 2.5 s, and what processes are doing every 15 s (about 0.2% of one core), so the graphs and Last 10 min show what you missed."
        menu.addItem(background)
        let login = item("Launch at Login", #selector(menuToggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        if !AX.isTrusted { menu.addItem(item("Grant Accessibility Access…", #selector(menuGrantAX))) }
        if !LiveMenuBarStream.hasPermission {
            menu.addItem(item(hasOverflow ? "Allow Screen Recording (hides «, shows real icons)…" : "Allow Screen Recording (shows real icons)…", #selector(menuGrantScreen)))
        }
        menu.addItem(item("Keep Working During Downtime…", #selector(menuDowntime)))
        model.fanControl.refreshState()
        if model.fanControl.isInstalled { menu.addItem(item("Remove Fan Control (fans back to automatic)", #selector(menuFansOff))) }
        menu.addItem(.separator())
        menu.addItem(item("Save Diagnostics", #selector(menuDiagnostics)))
        menu.addItem(item("Quit Tuck", #selector(menuQuit), key: "q"))
    }

    private func item(_ title: String, _ sel: Selector, key: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: key)
        i.target = self
        return i
    }

    @objc private func menuOpenNotch() { notch.open() }

    @objc private func menuToggleBackgroundStats() {
        model.systemStats.recordsInBackground.toggle()
        dlog("stats: background recording \(model.systemStats.recordsInBackground ? "on" : "off")")
    }

    /// Screen Time only lists apps it has seen in the foreground, and Tuck (a menu bar agent)
    /// never is, so it can't be added to Downtime's Always Allowed. Come to the front for a moment
    /// so it's recorded, then open that list.
    func registerWithScreenTime() {
        NSApp.setActivationPolicy(.regular)
        let w = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 360, height: 90), styleMask: [.titled], backing: .buffered, defer: false)
        w.title = "Tuck"
        let label = NSTextField(wrappingLabelWithString: "Registering Tuck with Screen Time…\nNext: switch Tuck on in Always Allowed.")
        label.frame = CGRect(x: 20, y: 15, width: 320, height: 60)
        w.contentView?.addSubview(label)
        w.isReleasedWhenClosed = false
        w.center()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        dlog("screen time: in front")
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            w.orderOut(nil)
            NSApp.setActivationPolicy(.accessory)
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Screen-Time-Settings.extension")!)
            dlog("screen time: back to accessory")
        }
    }
    @objc private func menuArrange() { toggleArranging() }
    @objc private func menuGrantAX() { requestAccessibility() }
    @objc private func menuGrantScreen() { requestScreenRecording() }
    @objc private func menuDowntime() { registerWithScreenTime() }
    @objc private func menuToggleColor(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let c = IconColor(rawValue: raw) else { return }
        if model.iconColors.contains(c) { model.iconColors.remove(c) } else { model.iconColors.insert(c) }
    }
    @objc private func menuDefaultColors() { model.iconColors = IconPalette.defaultAllowed }
    @objc private func menuNoColors() { model.iconColors = [] }
    @objc private func menuQuit() {
        icon.reveal() // leave the user's icons visible while Tuck isn't running
        Task {
            await setSystemOverflow(expanded: false)
            NSApp.terminate(nil)
        }
    }
    @objc private func menuToggleLive() {
        if !LiveMenuBarStream.hasPermission { requestScreenRecording(); liveEnabled = true; return }
        liveEnabled.toggle()
    }
    @objc private func menuToggleChevron() {
        cover.isEnabled.toggle()
        if cover.isEnabled { Task { await updateCover(force: true) } }
    }
    @objc private func menuFansOff() { model.fanControl.disable() }

    @objc private func menuToggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { NSLog("Tuck: login item error \(error)") }
    }

    @objc private func menuDiagnostics() {
        Task { await saveDiagnostics() }
    }

    // MARK: Diagnostics

    private func saveDiagnostics() async {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Tuck/Diagnostics", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        var lines: [String] = []
        lines.append("Tuck diagnostics \(stamp)")
        lines.append("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        lines.append("geometry \(model.geometry)")
        lines.append("tuck icon frame=\(icon.item.button?.window?.frame ?? .zero) arranging=\(model.isArranging)")
        lines.append("overflow expanded=\(MenuBarScanner.overflowExpanded(leftOf: model.geometry.notchRect.minX))")
        lines.append("ax=\(AX.isTrusted) screen=\(LiveMenuBarStream.hasPermission) live=\(liveEnabled)")
        let all = await scan()
        lines.append("\n# items (\(all.count))")
        for i in all {
            lines.append("\(i.isVisible ? "VISIBLE" : "hidden ") \(i.frame) \(i.displayName) [\(i.id)] actions=\(AX.actions(i.element))")
        }
        lines.append("\n# tucked: \(tucked(from: all).map(\.displayName))")
        if let pid = MenuBarScanner.menuBarAgentPID {
            lines.append("\n# MenuBarAgent slots: \(MenuBarScanner.menuBarAgentSlots(pid: pid).map { "\(Int($0.minX))+\(Int($0.width))" })")
            lines.append("# MenuBarAgent items: \(MenuBarScanner.agentItemFrames(pid: pid).map { "\(Int($0.minX))+\(Int($0.width))" })")
        }
        let txt = base.appendingPathComponent("tuck-\(stamp).txt")
        try? lines.joined(separator: "\n").write(to: txt, atomically: true, encoding: .utf8)

        if LiveMenuBarStream.hasPermission {
            let f = model.geometry.screenFrame
            let strip = CGRect(x: f.minX, y: 0, width: f.width, height: model.geometry.notchSize.height + 2)
            if let img = await SafeCapture.image(in: strip) {
                let rep = NSBitmapImageRep(cgImage: img)
                try? rep.representation(using: .png, properties: [:])?.write(to: base.appendingPathComponent("menubar-\(stamp).png"))
            }
        }
        for item in all {
            guard let g = model.glyphs[item.id], let tiff = g.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { continue }
            let safe = item.id.map { $0.isLetter || $0.isNumber ? $0 : "_" }
            try? rep.representation(using: .png, properties: [:])?.write(to: base.appendingPathComponent("glyph-\(String(safe)).png"))
        }
        NSWorkspace.shared.activateFileViewerSelecting([txt])
    }
}
