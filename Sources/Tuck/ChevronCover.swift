import AppKit
import ScreenCaptureKit

/// Hides macOS's own "Show Hidden Menu Bar Items" chevron (the « button that appears whenever
/// any icon is hidden). There's no API to turn it off, so a small window covers it.
///
/// **Live (normally):** the window shows the menu bar *live*, the way blur effects do, through
/// WindowServer backdrop layers (`LiveCover`): over the « it shows the empty bar 26 pt to its
/// right (the start of Tuck's divider), everywhere else itself. Nothing is captured, nothing goes
/// stale: wallpapers that change, VoiceInk's recorder, a game under a hiding bar all show as they
/// are, every frame. No Screen Recording needed.
///
/// **Picture (fallback,** if those private classes are gone or there's no empty bar right of the
/// «): a still of the bar beside the «, retaken every few seconds (see `backdrop`).
///
/// Either way, while the app in front hides the menu bar (a game, full-screen video), the cover
/// steps aside. Clicks on it act like clicks on Tuck's icon. Not shown on full-screen spaces (no
/// `.fullScreenAuxiliary`), where the menu bar is hidden.
@MainActor
final class ChevronCover {
    private let window: NSPanel
    private let view = CoverView()
    var onClick: (NSEvent?) -> Void = { _ in }
    private var current: CGRect?         // AX coords of the area we cover (the whole window)
    /// The cover shows the bar live (`LiveCover`), not a picture.
    private var isLive = false
    private var generation = 0
    /// The chevron hugs the first visible icon (our divider), so it sits a fixed distance left of
    /// it. Learned on each capture; lets the cover follow the divider instantly.
    private var offsetFromDivider: CGFloat?
    private var stale = false
    /// Where the empty bar used as backdrop sits relative to the cover (x offset, width).
    private var blankOffset: (dx: CGFloat, width: CGFloat)?
    /// The last `update` that couldn't be pictured because the menu bar was hidden.
    private var pending: (chevron: CGRect, blank: CGRect?, divider: CGRect?)?
    /// The last `update` (what to re-picture once the spot is clear again).
    private var lastRequest: (chevron: CGRect, blank: CGRect?, divider: CGRect?)?
    /// The menu bar is hidden by the app in front: the real « (if any) shows meanwhile.
    private var obstructed = false
    private var watchTimer: Timer?

    var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "tuck.hideChevron") as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: "tuck.hideChevron")
            if !newValue { hide() }
        }
    }

    init() {
        window = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.onClick = { [weak self] e in self?.onClick(e) }
    }

    /// The cover's window while it shows (for captures that should keep it).
    var windowID: CGWindowID? { window.isVisible ? CGWindowID(window.windowNumber) : nil }

    /// Lets a synthetic click reach the real chevron underneath.
    func setPassthrough(_ on: Bool) { window.ignoresMouseEvents = on }

    func hide() {
        generation += 1
        current = nil
        blankOffset = nil
        offsetFromDivider = nil
        pending = nil
        lastRequest = nil
        obstructed = false
        isLive = false
        watch(false)
        window.orderOut(nil)
    }

    // MARK: Stepping aside for other windows

    /// Polls the window list (≈0.3 ms; no capture) while there's a « to cover.
    private func watch(_ on: Bool) {
        if !on { watchTimer?.invalidate(); watchTimer = nil; return }
        guard watchTimer == nil else { return }
        let t = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkObstruction() }
        }
        t.tolerance = 0.05
        watchTimer = t
    }

    /// The cover plus the bar it's pictured from (the blank stretch on its left, 2 pt on its right).
    private var sampledArea: CGRect? {
        if let area = current {
            let blank = blankOffset.map { CGRect(x: area.minX + $0.dx, y: area.minY, width: $0.width, height: area.height) } ?? area
            return area.union(blank).insetBy(dx: -3, dy: 0)
        }
        if let p = pending {
            let area = Self.area(for: p.chevron)
            return area.union(p.blank ?? area).insetBy(dx: -3, dy: 0)
        }
        return nil
    }

    private func checkObstruction() {
        guard let rect = sampledArea else { watch(false); return }
        let why = obstruction(rect)
        guard (why != nil) != obstructed else { return }
        if isLive {
            // Nothing to re-picture: just out of the way while the bar is hidden.
            obstructed = why != nil
            if let why { dlog("cover: \(why) — stepping aside"); window.orderOut(nil) } else { window.orderFrontRegardless() }
            return
        }
        if let why {
            dlog("cover: \(why) — stepping aside")
            stepAside()
        } else {
            obstructed = false
            // Re-pictured before it goes back up: the bar can look different now (another space,
            // the bar sliding in over a game).
            if let p = pending ?? lastRequest {
                pending = nil
                Task { await update(chevron: p.chevron, blank: p.blank, divider: p.divider, force: true) }
            }
        }
    }

    private func stepAside() {
        obstructed = true
        if pending == nil { pending = lastRequest }
        current = nil
        generation += 1 // a capture in flight would show the cover again
        window.orderOut(nil)
    }

    /// The front app or space changed: a menu bar that was hidden may be back for good.
    func resetHiddenBar() {
        barWasHidden = false
        // The bar takes a moment to slide back in after the app that hid it goes.
        latchAfter = Date().addingTimeInterval(1.5)
    }
    private var latchAfter = Date.distantPast

    /// The menu bar was seen hidden (or sliding) since the front app or space last changed: an app
    /// that hides the bar (a game, a full-screen video) is in front, and when the bar slides in
    /// over it, it doesn't look like the picture.
    private var barWasHidden = false

    /// Why the cover can't show over `rect` (AX coords) right now, or nil: the menu bar isn't at
    /// rest at the top of the screen (hidden, or sliding). One window-list read (≈0.2 ms CPU).
    private func obstruction(_ rect: CGRect) -> String? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        let barLevel = Int(CGWindowLevelForKey(.mainMenuWindow))
        // The bar's own background (wallpaper and tint), a WindowServer window at the menu level.
        let barResting = list.contains { w in
            guard (w[kCGWindowOwnerName as String] as? String) == "Window Server",
                  (w[kCGWindowLayer as String] as? Int) == barLevel, let b = w[kCGWindowBounds as String] else { return false }
            var r = CGRect.zero
            return CGRectMakeWithDictionaryRepresentation(b as! CFDictionary, &r) && r.height < 60
                && r.minX <= rect.minX && r.maxX >= rect.maxX
                && r.minY <= rect.minY + 0.5 && r.minY >= rect.minY - 2 && r.maxY >= rect.maxY - 0.5
        }
        if !barResting {
            if !isLive, Date() >= latchAfter { barWasHidden = true }
            return "the menu bar is hidden or moving"
        }
        // (Live, the cover matches a bar that slides in over a game too; a picture doesn't.)
        if barWasHidden, !isLive { return "the menu bar is hidden by the app in front" }
        return nil
    }

    /// Is another app's window above the bar over `rect` (AX)? VoiceInk, for one, keeps a large,
    /// mostly transparent window over the notch area all the time, so this says nothing about
    /// what's visible, only that an unfiltered capture could contain someone else's pixels.
    static func windowAbove(_ rect: CGRect) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return false }
        let own = ProcessInfo.processInfo.processIdentifier
        let agent = MenuBarScanner.menuBarAgentPID
        let barLevel = Int(CGWindowLevelForKey(.mainMenuWindow))
        return list.contains { w in
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != own, pid != agent,
                  (w[kCGWindowOwnerName as String] as? String) != "Window Server",
                  (w[kCGWindowLayer as String] as? Int ?? 0) > barLevel,
                  let b = w[kCGWindowBounds as String] else { return false }
            var r = CGRect.zero
            return CGRectMakeWithDictionaryRepresentation(b as! CFDictionary, &r) && r.intersects(rect)
        }
    }

    private static func area(for chevron: CGRect) -> CGRect {
        // Just the button (a hair wider), not the full bar height: the bar draws a hairline
        // along its bottom edge that the backdrop wouldn't have.
        CGRect(x: chevron.minX - 2, y: chevron.minY, width: chevron.width + 4, height: chevron.height).integral
    }

    /// Recaptures the backdrop for the spot already covered (no menu bar scan): keeps the cover in
    /// step with a wallpaper that changes under it. The caller makes sure no Tuck panel is over
    /// the bar.
    func refreshBackdrop() async {
        guard isEnabled, !isLive, window.isVisible, !stale, !obstructed, let area = current, let b = blankOffset,
              let screen = NSScreen.screens.first(where: { NSScreen.toAX($0.frame).contains(CGPoint(x: area.midX, y: area.midY)) })
        else { return }
        let gen = generation
        let blank = CGRect(x: area.minX + b.dx, y: area.minY, width: b.width, height: area.height)
        guard let image = await Self.backdrop(of: area, blank: blank, on: screen), gen == generation, current == area,
              obstruction(sampledArea ?? area) == nil // a window arrived during the capture
        else { return }
        view.showPicture(image)
    }

    /// Moves the cover along with the divider right away (the backdrop is refreshed separately).
    func follow(dividerMinX: CGFloat) {
        guard let current, let offset = offsetFromDivider, window.isVisible else { return }
        let x = (dividerMinX - offset).rounded()
        guard abs(x - current.minX) >= 0.5 else { return }
        self.current = CGRect(x: x, y: current.minY, width: current.width, height: current.height)
        var f = window.frame
        f.origin.x = x
        window.setFrame(f, display: false)
        if !isLive { stale = true } // live, the window shows whatever is under it at once
    }

    /// Covers `chevron` (AX coords), or hides the cover when there's no chevron.
    /// - Parameter blank: a stretch of empty menu bar beside the chevron (AX coords), used to
    ///   measure how the bar tints the wallpaper.
    /// - Parameter divider: Tuck's divider (its slot, AX): the empty bar the live cover shows.
    func update(chevron: CGRect?, blank: CGRect?, divider: CGRect?, force: Bool = false) async {
        let dividerMinX = divider?.minX
        guard isEnabled, let chevron, chevron.width > 0,
              let screen = NSScreen.screens.first(where: { NSScreen.toAX($0.frame).contains(CGPoint(x: chevron.midX, y: chevron.midY)) })
        else { hide(); return }
        if let plan = LiveCover.plan(chevron: chevron, divider: divider),
           view.showLive(width: plan.frame.width, cover: plan.cover, shift: plan.shift, screen: screen) {
            if !force, isLive, current == plan.frame, window.isVisible || obstructed { return }
            generation += 1 // drops a picture capture in flight
            if !isLive { dlog("cover: live over « at \(Int(chevron.minX)) (window \(plan.frame))") }
            isLive = true
            current = plan.frame
            blankOffset = nil
            pending = nil
            lastRequest = (chevron, blank, divider)
            offsetFromDivider = dividerMinX.map { $0 - plan.frame.minX }
            stale = false
            let cocoa = CGRect(x: plan.frame.minX, y: NSScreen.primaryHeight - plan.frame.maxY, width: plan.frame.width, height: plan.frame.height)
            window.setFrame(cocoa, display: true)
            watch(true)
            obstructed = obstruction(plan.frame) != nil
            if obstructed { window.orderOut(nil) } else { window.orderFrontRegardless() }
            return
        }
        // Picture fallback: needs Screen Recording.
        guard LiveMenuBarStream.hasPermission else { hide(); return }
        if isLive { isLive = false; current = nil }
        if current == nil { dlog("cover: picture (no live cover: divider \(divider.map { "\($0)" } ?? "-"), « \(chevron))") }
        let area = Self.area(for: chevron)
        if !force, !stale, area == current, window.isVisible { return }
        generation += 1
        let gen = generation
        lastRequest = (chevron, blank, divider)
        watch(true)
        // Another window there (its pixels would end up in the picture), or no bar to match:
        // macOS's « shows until that's over.
        let sampled = area.union(blank ?? area).insetBy(dx: -3, dy: 0)
        if obstruction(sampled) != nil { pending = lastRequest; stepAside(); return }
        guard let image = await Self.backdrop(of: area, blank: blank, on: screen) else { hide(); return }
        guard gen == generation else { return }
        if obstruction(sampled) != nil { pending = lastRequest; stepAside(); return } // arrived during the capture
        pending = nil
        obstructed = false
        current = area
        blankOffset = blank.map { ($0.minX - area.minX, $0.width) }
        stale = false
        offsetFromDivider = dividerMinX.map { $0 - area.minX }
        view.showPicture(image)
        let cocoa = CGRect(x: area.minX, y: NSScreen.primaryHeight - area.maxY, width: area.width, height: area.height)
        window.setFrame(cocoa, display: true)
        window.orderFrontRegardless()
    }

    /// What `area` would look like without «: per row, a blend from the bar just left of it (the
    /// empty stretch `blank`) to the bar just right of it (the empty start of Tuck's divider),
    /// so both edges meet the real bar exactly. Captured as composited on screen, tint and bottom
    /// edge included; our cover overlaps neither side. Without a blank stretch: the bare
    /// wallpaper under the bar.
    private static func backdrop(of area: CGRect, blank: CGRect?, on screen: NSScreen) async -> CGImage? {
        guard let blank, blank.width >= 2 else { return await bareCapture(of: area, on: screen) }
        let right = CGRect(x: area.maxX + 0.5, y: area.minY, width: 2, height: area.height)
        let union = area.union(CGRect(x: blank.minX, y: area.minY, width: blank.width, height: area.height)).union(right)
        // Exactly as on screen where nothing is over the bar. Otherwise without the windows above
        // it (else their pixels, e.g. VoiceInk's recorder, would be frozen into the cover); such a
        // capture renders the bar ~1.5 levels lighter, which is the lesser evil.
        let image = windowAbove(union) ? await barCapture(of: union, on: screen) : await SafeCapture.image(in: union)
        guard let real = image, var buf = RGBA(real) else { return nil }
        let scale = CGFloat(buf.width) / union.width
        func px(_ x: CGFloat) -> Int { min(max(Int(((x - union.minX) * scale).rounded()), 0), buf.width) }
        let leftCols = max(px(blank.maxX) - 2, 0)..<px(blank.maxX)
        let rightCols = px(right.minX)..<min(px(right.minX) + 2, buf.width)
        let dstLo = px(area.minX), dstHi = px(area.maxX)
        guard !leftCols.isEmpty, dstHi > dstLo else { return nil }
        for y in 0..<buf.height {
            func average(_ cols: Range<Int>) -> [Double] {
                var sum = [0.0, 0.0, 0.0, 0.0]
                for x in cols { for c in 0..<4 { sum[c] += Double(buf.bytes[(y * buf.width + x) * 4 + c]) } }
                return sum.map { $0 / Double(cols.count) }
            }
            let l = average(leftCols)
            let r = rightCols.isEmpty ? l : average(rightCols)
            for x in dstLo..<dstHi {
                let t = (Double(x - dstLo) + 0.5) / Double(dstHi - dstLo)
                let i = (y * buf.width + x) * 4
                for c in 0..<4 { buf.bytes[i + c] = UInt8((l[c] + (r[c] - l[c]) * t).rounded()) }
            }
        }
        return buf.image()?.cropping(to: CGRect(x: dstLo, y: 0, width: dstHi - dstLo, height: buf.height))
    }

    /// `area` as composited on screen, minus every window above the bar (Tuck's own, overlays like
    /// VoiceInk's recorder, menus): just the bar and what it shows. Same pixels as an unfiltered
    /// capture where nothing is over the bar.
    static func barCapture(of area: CGRect, on screen: NSScreen) async -> CGImage? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
              let display = content.displays.first(where: { $0.displayID == id })
        else { return nil }
        let barLevel = Int(CGWindowLevelForKey(.mainMenuWindow))
        let agent = MenuBarScanner.menuBarAgentPID
        let excluded = content.windows.filter { w in
            w.windowLayer > barLevel && w.frame.intersects(area)
                && w.owningApplication?.processID != agent && w.owningApplication?.bundleIdentifier != "com.apple.MenuBarAgent"
        }
        let filter = SCContentFilter(display: display, excludingWindows: excluded)
        let config = SCStreamConfiguration()
        let displayOrigin = NSScreen.toAX(screen.frame).origin
        config.sourceRect = area.offsetBy(dx: -displayOrigin.x, dy: -displayOrigin.y)
        let scale = screen.backingScaleFactor
        config.width = Int(area.width * scale)
        config.height = Int(area.height * scale)
        config.showsCursor = false
        config.captureResolution = .best
        return await SafeCapture.image(filter: filter, configuration: config)
    }

    /// The screen as it looks without the menu bar's icon layer (and without us).
    private static func bareCapture(of area: CGRect, on screen: NSScreen) async -> CGImage? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
              let display = content.displays.first(where: { $0.displayID == id })
        else { return nil }
        // The status icons are composited into a WindowServer-owned, bar-sized window at the main
        // menu level; leave it (and our own windows) out to see what's underneath.
        let own = ProcessInfo.processInfo.processIdentifier
        let barLevel = Int(CGWindowLevelForKey(.mainMenuWindow))
        let screenAX = NSScreen.toAX(screen.frame)
        let excluded = content.windows.filter { w in
            if w.owningApplication?.processID == own { return true }
            if w.windowLayer >= barLevel, w.frame.minY <= screenAX.minY + 1, w.frame.height < 60,
               w.frame.width >= screenAX.width - 1 { return true }
            return w.owningApplication?.bundleIdentifier == "com.apple.MenuBarAgent"
        }
        let filter = SCContentFilter(display: display, excludingWindows: excluded)
        let config = SCStreamConfiguration()
        let displayOrigin = NSScreen.toAX(screen.frame).origin
        config.sourceRect = area.offsetBy(dx: -displayOrigin.x, dy: -displayOrigin.y)
        let scale = screen.backingScaleFactor
        config.width = Int(area.width * scale)
        config.height = Int(area.height * scale)
        config.showsCursor = false
        config.captureResolution = .best
        return await SafeCapture.image(filter: filter, configuration: config)
    }
}


/// A plain 8-bit RGBA pixel buffer (premultiplied, sRGB-ish device RGB).
private struct RGBA {
    var bytes: [UInt8]
    let width: Int, height: Int

    init?(_ image: CGImage, width: Int? = nil, height: Int? = nil) {
        let w = width ?? image.width, h = height ?? image.height
        self.width = w; self.height = h
        bytes = [UInt8](repeating: 0, count: w * h * 4)
        let ok = bytes.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        if !ok { return nil }
    }

    func image() -> CGImage? {
        let data = Data(bytes) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// The cover's content: a picture, or the live bar (two `LiveCover` backdrop layers).
/// Layer-hosting, so changes show at once.
private final class CoverView: NSView {
    var onClick: (NSEvent?) -> Void = { _ in }
    private let picture = CALayer()
    private var backdrops: [CALayer] = []
    private var liveKey: [AnyHashable] = []

    init() {
        super.init(frame: .zero)
        layer = CALayer()
        wantsLayer = true
        picture.contentsGravity = .resize
        layer?.addSublayer(picture)
    }
    required init?(coder: NSCoder) { fatalError() }

    func showPicture(_ image: CGImage) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        backdrops.forEach { $0.removeFromSuperlayer() }
        backdrops = []; liveKey = []
        picture.isHidden = false
        picture.contents = image
        picture.frame = bounds
        CATransaction.commit()
    }

    /// Shows the bar live. False if the private classes aren't there.
    func showLive(width: CGFloat, cover: CGFloat, shift: CGFloat, screen: NSScreen) -> Bool {
        let space = screen.colorSpace?.cgColorSpace ?? CGColorSpace(name: CGColorSpace.displayP3)!
        let scale = screen.backingScaleFactor
        let key: [AnyHashable] = [width, cover, shift, scale, (space.name as String?) ?? ""]
        if key == liveKey, !backdrops.isEmpty { return true }
        guard let layers = LiveCover.layers(width: width, cover: cover, shift: shift, scale: scale, space: space) else { return false }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        backdrops.forEach { $0.removeFromSuperlayer() }
        picture.isHidden = true
        picture.contents = nil
        backdrops = layers
        for l in layers { l.frame = bounds; layer?.addSublayer(l) }
        liveKey = key
        CATransaction.commit()
        return true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        picture.frame = bounds
        backdrops.forEach { $0.frame = bounds }
        CATransaction.commit()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) { onClick(event) }
    override func rightMouseDown(with event: NSEvent) {}
    override func rightMouseUp(with event: NSEvent) { onClick(event) }
    override func accessibilityHitTest(_ point: NSPoint) -> Any? { nil }
}

/// A live view of the menu bar with the « taken out, drawn by WindowServer like a blur effect.
///
/// A `CABackdropLayer` shows what's behind its window, live, every frame (it's what vibrancy and
/// Liquid Glass are made of; no screen capture, no recording indicator). A `displacementMap`
/// filter makes each pixel show what's elsewhere: red × `inputAmount` pt moves sampling to the
/// right, green × amount down, blue is the opacity. The map is colour-managed into the screen's
/// space, so it's made in that space (in device RGB, pure red arrived as 0.92 red + 0.2 green:
/// a shorter, diagonal shift). The layer spans the « and the empty bar right of it; over the «
/// it shows the bar `shift` pt to the right, elsewhere itself. One layer lets ~3% of what's
/// under it through; a second one on top of the first brings that to ~0.1% (it sees the first,
/// which already hides the «). Measured exact to the point, live.
///
/// Private QuartzCore classes, probed at runtime: if they're missing, `layers` returns nil and
/// the cover falls back to a picture.
enum LiveCover {
    /// The window (AX) and its layout, or nil if there's no empty bar to show over the «: the «
    /// sits 8 pt left of the first icon in the bar, which must be Tuck's divider, with its glyph
    /// (its last ~24 pt) out of the way.
    static func plan(chevron: CGRect, divider: CGRect?) -> (frame: CGRect, cover: CGFloat, shift: CGFloat)? {
        guard let d = divider, d.minX >= chevron.maxX - 1, d.minX <= chevron.maxX + 14 else { return nil }
        let minX = (chevron.minX - 2).rounded(.down)
        let cover = (chevron.maxX + 2).rounded(.up) - minX
        let shift = cover + 4
        let width = cover + shift
        guard minX + width <= d.maxX - 32 else { return nil }
        // Full bar height except its bottom row (the hairline under the bar, kept real).
        return (CGRect(x: minX, y: d.minY, width: width, height: d.height - 1), cover, shift)
    }

    static func layers(width: CGFloat, cover: CGFloat, shift: CGFloat, scale: CGFloat, space: CGColorSpace) -> [CALayer]? {
        guard let backdropClass = NSClassFromString("CABackdropLayer") as? CALayer.Type,
              let filterClass = NSClassFromString("CAFilter") as? NSObject.Type,
              filterClass.responds(to: NSSelectorFromString("filterWithType:")),
              let mask = mask(width: width, cover: cover, scale: scale, space: space)
        else { return nil }
        var layers: [CALayer] = []
        for _ in 0..<2 {
            guard let filter = filterClass.perform(NSSelectorFromString("filterWithType:"), with: "displacementMap")?
                    .takeUnretainedValue() as? NSObject,
                  (filter.value(forKey: "inputKeys") as? [String])?.contains("inputMaskImage") == true
            else { return nil }
            filter.setValue(mask, forKey: "inputMaskImage")
            filter.setValue(shift, forKey: "inputAmount")
            let b = backdropClass.init()
            b.setValue(true, forKey: "windowServerAware")
            b.filters = [filter]
            layers.append(b)
        }
        return layers
    }

    /// Red 1 over the cover's columns, 0 elsewhere; no vertical move; opaque.
    private static func mask(width: CGFloat, cover: CGFloat, scale: CGFloat, space: CGColorSpace) -> CGImage? {
        let n = max(1, Int((width * scale).rounded(.up))), rows = 2
        var px = [UInt8](repeating: 0, count: n * rows * 4)
        for y in 0..<rows { for i in 0..<n {
            let p = (y * n + i) * 4
            px[p] = (CGFloat(i) + 0.5) / scale < cover ? 255 : 0
            px[p + 2] = 255
            px[p + 3] = 255
        } }
        return px.withUnsafeMutableBytes { buf in
            CGContext(data: buf.baseAddress, width: n, height: rows, bitsPerComponent: 8, bytesPerRow: n * 4,
                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        }
    }
}
