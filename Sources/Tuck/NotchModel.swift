import AppKit
import SwiftUI

/// Geometry of the (real or virtual) notch on a given screen.
struct NotchGeometry: Equatable {
    var screenFrame: CGRect   // Cocoa global coords
    var hasNotch: Bool
    var notchSize: CGSize

    init(screen: NSScreen) {
        screenFrame = screen.frame
        let top = screen.safeAreaInsets.top
        if top > 0, let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea {
            hasNotch = true
            notchSize = CGSize(width: screen.frame.width - l.width - r.width, height: top)
        } else {
            hasNotch = false
            let menuBar = screen.frame.maxY - screen.visibleFrame.maxY
            notchSize = CGSize(width: 190, height: menuBar > 0 ? menuBar : 24)
        }
    }

    /// The notch rect in Cocoa global coordinates.
    var notchRect: CGRect {
        CGRect(x: screenFrame.midX - notchSize.width / 2, y: screenFrame.maxY - notchSize.height,
               width: notchSize.width, height: notchSize.height)
    }

    static func preferredScreen() -> NSScreen? {
        NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main ?? NSScreen.screens.first
    }
}

@MainActor
final class NotchModel: ObservableObject {
    enum Phase: Equatable { case closed, peeking, open }

    @Published var phase: Phase = .closed
    @Published var geometry: NotchGeometry
    @Published var items: [MenuBarItem] = []
    @Published var glyphs: [String: NSImage] = [:]
    /// CPU / RAM / GPU / temperature, read natively (see SystemStats); sampled while open.
    let systemStats = SystemStats()
    /// Titles and links of the T3 Code threads behind activities.
    let threads = T3Threads()
    /// The reading whose detail view is showing instead of the grid, if any.
    @Published var statDetail: StatKind? {
        didSet {
            systemStats.detailKind = statDetail
            // The panel's size depends on this. SwiftUI can drop the root view's redraw when this
            // changes right after another published change; ask once more on the next turn.
            DispatchQueue.main.async { [weak self] in self?.objectWillChange.send() }
        }
    }
    @Published var hoveredID: String?
    @Published var axGranted = AX.isTrusted
    @Published var screenGranted = LiveMenuBarStream.hasPermission
    @Published var isArranging = false
    /// While arranging: which of `items` are (or are about to be) in the notch.
    @Published var tuckedIDs: Set<String> = []
    @Published var awaitingRelaunch = false
    @Published var hoveredControl: String?
    @Published var pressedControl: String?

    struct Control { var frame: CGRect; var action: () -> Void } // frame in window (top-left) coords
    /// Not published: geometry bookkeeping only, read by the window controller's hit-testing.
    var controls: [String: Control] = [:]
    /// A draggable slider: `onChange(fraction 0…1, final)`; final is the release.
    struct Slider { var frame: CGRect; var onChange: (Double, Bool) -> Void }
    var sliders: [String: Slider] = [:]
    /// A list that scrolls (NotchScrollList): `scroll(dy)` with a scroll event's delta in points.
    struct ScrollArea { var frame: CGRect; var scroll: (CGFloat) -> Void }
    var scrollAreas: [String: ScrollArea] = [:]
    let fanControl = FanControl()
    @Published var isLive = false
    /// Minimum open width so the panel covers the system overflow it expands under itself.
    @Published var minOpenWidth: CGFloat = 0

    var onActivate: (MenuBarItem, _ rightClick: Bool) -> Void = { _, _ in }
    var onArrange: () -> Void = {}
    var onGrantAccessibility: () -> Void = {}
    var onGrantScreen: () -> Void = {}
    var onOpenMenu: () -> Void = {}
    var onOpenActivityMonitor: () -> Void = {}

    init(geometry: NotchGeometry) { self.geometry = geometry }

    var isOpen: Bool { phase == .open }

    // MARK: Layout

    static let tile = CGSize(width: 54, height: 42)
    static let spacing: CGFloat = 8
    static let maxColumns = 7
    static let shoulder: CGFloat = 14   // concave top corner radius when open
    static let sidePadding: CGFloat = 22
    static let shadowPad: CGFloat = 28  // window margin for the drop shadow

    var columns: Int { max(1, min(items.count, Self.maxColumns)) }
    var rows: Int { items.isEmpty ? 0 : Int(ceil(Double(items.count) / Double(Self.maxColumns))) }

    var showsGrid: Bool { axGranted && !items.isEmpty && statDetail == nil }

    /// The detail view's content area.
    static let detailContent = CGSize(width: 600, height: 220)

    var openSize: CGSize {
        let n = geometry.notchSize
        let headerAndCaption = n.height + 34
        if statDetail != nil {
            let width = min(geometry.screenFrame.width - 40, max(n.width + 230, Self.detailContent.width + 2 * (Self.sidePadding + Self.shoulder)))
            return CGSize(width: width, height: headerAndCaption + Self.detailContent.height)
        }
        if !showsGrid {
            return CGSize(width: max(n.width + 230, 420, minOpenWidth), height: headerAndCaption + 92)
        }
        let gridW = CGFloat(columns) * Self.tile.width + CGFloat(columns - 1) * Self.spacing
        let gridH = CGFloat(rows) * Self.tile.height + CGFloat(rows - 1) * Self.spacing
        let width = min(geometry.screenFrame.width - 40,
                        max(n.width + 230, gridW + 2 * (Self.sidePadding + Self.shoulder), minOpenWidth))
        return CGSize(width: width, height: headerAndCaption + gridH + 14)
    }

    var closedSize: CGSize {
        let n = geometry.notchSize
        switch phase {
        case .peeking: return CGSize(width: n.width + 2 * 6, height: n.height + 5)
        default: return CGSize(width: n.width + 2 * 6, height: n.height)
        }
    }

    var currentSize: CGSize { phase == .open ? openSize : closedSize }

    /// The detail view's panel size (see openSize).
    private var detailSize: CGSize {
        let n = geometry.notchSize
        return CGSize(width: min(geometry.screenFrame.width - 40, max(n.width + 230, Self.detailContent.width + 2 * (Self.sidePadding + Self.shoulder))),
                      height: n.height + 34 + Self.detailContent.height)
    }

    /// Window frame big enough for the open state plus shadow, anchored to the top centre. It's
    /// also big enough for the detail view from the start: resizing the window while open makes
    /// macOS draw one frame of the old contents shifted (the grid jumping over the header).
    var openWindowFrame: CGRect {
        let o = openSize, d = detailSize
        let s = CGSize(width: max(o.width, d.width), height: max(o.height, d.height))
        let w = s.width + 2 * Self.shadowPad, h = s.height + Self.shadowPad
        let f = geometry.screenFrame
        return CGRect(x: f.midX - w / 2, y: f.maxY - h, width: w, height: h)
    }

    /// Exactly the notch (+ its small shoulders): nothing else in the menu bar is covered.
    var closedWindowFrame: CGRect {
        let n = geometry.notchSize
        let w = n.width + 2 * 6, h = n.height + 6
        let f = geometry.screenFrame
        return CGRect(x: f.midX - w / 2, y: f.maxY - h, width: w, height: h)
    }

    /// Where the mouse must be to trigger opening (Cocoa global coords).
    var hotRect: CGRect {
        let r = geometry.notchRect
        if geometry.hasNotch { return r.insetBy(dx: -6, dy: 0) }
        // No notch: a slim strip at the very top centre.
        return CGRect(x: r.minX, y: r.maxY - 6, width: r.width, height: 6)
    }

    /// Where the mouse may roam while open without closing it.
    var openRect: CGRect {
        let s = openSize, f = geometry.screenFrame
        return CGRect(x: f.midX - s.width / 2, y: f.maxY - s.height, width: s.width, height: s.height).insetBy(dx: -10, dy: -12)
    }

    /// Which colours tiles may show (see IconPalette). Changing it redraws every tile.
    @Published var iconColors: Set<IconColor> = IconPalette.allowed {
        didSet { IconPalette.allowed = iconColors; tinted.removeAll() }
    }
    private var tinted: [String: (source: NSImage, image: NSImage)] = [:]

    func icon(for item: MenuBarItem) -> NSImage? {
        guard let g = glyphs[item.id] else { return nil }
        if let t = tinted[item.id], t.source === g { return t.image }
        let image = IconPalette.apply(g, allowed: iconColors)
        tinted[item.id] = (g, image)
        return image
    }

    func appIcon(for item: MenuBarItem) -> NSImage? {
        guard item.stat == nil else { return nil } // Tuck's own tiles
        return NSRunningApplication(processIdentifier: item.pid)?.icon
    }

    var hoveredItem: MenuBarItem? { items.first { $0.id == hoveredID } }
}
