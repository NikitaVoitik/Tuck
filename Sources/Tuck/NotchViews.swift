import SwiftUI

// MARK: - Shape

/// The notch silhouette: concave "shoulders" flaring into the menu bar at the top,
/// generously rounded corners at the bottom — the same language the hardware notch uses.
struct NotchShape: Shape {
    var topRadius: CGFloat
    var bottomRadius: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(topRadius, bottomRadius) }
        set { topRadius = newValue.first; bottomRadius = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        let t = topRadius, b = min(bottomRadius, (rect.height - t) / 1.2, (rect.width - 2 * t) / 2)
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addQuadCurve(to: CGPoint(x: rect.minX + t, y: rect.minY + t), control: CGPoint(x: rect.minX + t, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.minX + t, y: rect.maxY - b))
        p.addQuadCurve(to: CGPoint(x: rect.minX + t + b, y: rect.maxY), control: CGPoint(x: rect.minX + t, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.maxX - t - b, y: rect.maxY))
        p.addQuadCurve(to: CGPoint(x: rect.maxX - t, y: rect.maxY - b), control: CGPoint(x: rect.maxX - t, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.maxX - t, y: rect.minY + t))
        p.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY), control: CGPoint(x: rect.maxX - t, y: rect.minY))
        p.closeSubpath()
        return p
    }
}

// MARK: - Root

struct NotchRootView: View {
    @ObservedObject var model: NotchModel

    private var shape: NotchShape {
        model.isOpen ? NotchShape(topRadius: NotchModel.shoulder, bottomRadius: 26)
                     : NotchShape(topRadius: 6, bottomRadius: 12)
    }

    var body: some View {
        let size = model.currentSize
        ZStack(alignment: .top) {
            shape
                .fill(Color.black)
                .frame(width: size.width, height: size.height)
                .shadow(color: .black.opacity(model.isOpen ? 0.5 : 0), radius: 16, y: 6)

            if model.isOpen {
                NotchContent(model: model)
                    .frame(width: size.width, height: size.height, alignment: .top)
                    .transition(
                        .asymmetric(
                            insertion: .modifier(active: Reveal(progress: 0), identity: Reveal(progress: 1))
                                .animation(.spring(response: 0.34, dampingFraction: 0.9).delay(0.05)),
                            removal: .opacity.animation(.easeIn(duration: 0.08))
                        )
                    )
            }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(shape)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .environment(\.colorScheme, .dark)
    }
}

/// Content arrives slightly blurred and lifted, settling as the notch finishes opening.
private struct Reveal: ViewModifier {
    var progress: CGFloat
    func body(content: Content) -> some View {
        content
            .opacity(progress)
            .blur(radius: (1 - progress) * 6)
            .offset(y: (1 - progress) * -6)
    }
}

// MARK: - Content

private struct NotchContent: View {
    @ObservedObject var model: NotchModel

    var body: some View {
        VStack(spacing: 0) {
            header
                .frame(height: model.geometry.notchSize.height)
            Group {
                if !model.axGranted {
                    PermissionCard(
                        model: model,
                        symbol: "hand.raised.fill",
                        title: "Let Tuck see your menu bar",
                        message: "Tuck uses Accessibility to find and open menu bar icons.",
                        button: "Grant Access",
                        action: model.onGrantAccessibility)
                } else if let kind = model.statDetail {
                    StatDetailView(model: model, feed: model.systemStats.detail, fans: model.fanControl, kind: kind)
                        .transition(.opacity)
                } else if model.items.isEmpty {
                    EmptyCard(model: model)
                } else {
                    grid
                        .transition(.opacity)
                }
            }
            .padding(.top, 6)
            Spacer(minLength: 0)
            caption
                .frame(height: 28)
                .padding(.bottom, 2)
        }
        .padding(.horizontal, NotchModel.shoulder + 14)
    }

    private var header: some View {
        HStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "rectangle.topthird.inset.filled")
                    .font(.system(size: 11, weight: .semibold))
                Text("Tuck")
                    .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                if model.isLive {
                    LiveDot()
                }
            }
            .foregroundStyle(.white.opacity(0.92))
            Spacer(minLength: model.geometry.notchSize.width + 16)
            HStack(spacing: 2) {
                if model.isArranging {
                    NotchButton(id: "done", model: model, action: model.onArrange) { hover in
                        Text("Done")
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .padding(.horizontal, 9).padding(.vertical, 3)
                            .background(Capsule().fill(Color.accentColor.opacity(hover ? 1 : 0.85)))
                            .foregroundStyle(.white)
                    }
                } else {
                    HeaderButton(id: "arrange", symbol: "square.grid.2x2", model: model, action: model.onArrange)
                }
                HeaderButton(id: "menu", symbol: "ellipsis", model: model, action: model.onOpenMenu)
            }
        }
    }

    private var grid: some View {
        let cols = Array(repeating: GridItem(.fixed(NotchModel.tile.width), spacing: NotchModel.spacing), count: model.columns)
        return LazyVGrid(columns: cols, spacing: NotchModel.spacing) {
            ForEach(model.items) { item in
                // Hover + clicks are hit-tested by NotchWindowController (works without key focus).
                ItemTile(item: item, glyph: model.icon(for: item), appIcon: model.appIcon(for: item), stats: model.systemStats,
                         isHovered: model.hoveredID == item.id,
                         inMenuBar: model.isArranging && !model.tuckedIDs.contains(item.id))
            }
        }
    }

    private var caption: some View {
        HStack(spacing: 8) {
            Group {
                if model.statDetail != nil {
                    Text(model.systemStats.recordsInBackground ? "Updated every second · recorded in the background" : "Updated every second while the notch is open").foregroundStyle(.white.opacity(0.35))
                } else if let item = model.hoveredItem {
                    if model.isArranging {
                        let inNotch = model.tuckedIDs.contains(item.id)
                        let action = item.stat != nil ? (inNotch ? "hide" : "show in notch") : (inNotch ? "keep in menu bar" : "tuck into notch")
                        Text("\(item.displayName) · click to \(action)")
                            .foregroundStyle(.white.opacity(0.85))
                    } else if item.stat != nil {
                        Text("\(item.displayName) · click for details").foregroundStyle(.white.opacity(0.85))
                    } else {
                        Text(item.displayName).foregroundStyle(.white.opacity(0.85))
                    }
                } else if model.isArranging {
                    Text("Click icons to choose what lives in the notch").foregroundStyle(.white.opacity(0.55))
                } else if !model.items.isEmpty {
                    Text("\(model.items.count) tucked").foregroundStyle(.white.opacity(0.4))
                }
            }
            .font(.system(size: 11, weight: .medium, design: .rounded))
            .lineLimit(1)
            .truncationMode(.middle)
            .id(model.hoveredID ?? "-")
            .transition(.opacity)
            .animation(.easeOut(duration: 0.12), value: model.hoveredID)

            Spacer(minLength: 0)

            if model.axGranted && !model.screenGranted && !model.items.isEmpty {
                NotchButton(id: "live", model: model, action: model.onGrantScreen) { hover in
                    // Screen Recording is what hides macOS's « button and captures the real icons.
                    Label(model.awaitingRelaunch ? "Relaunch Tuck to finish" : "Allow Screen Recording",
                          systemImage: model.awaitingRelaunch ? "arrow.clockwise" : "record.circle")
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(hover ? 0.95 : 0.7))
                }
            }
        }
    }
}

// MARK: - Pieces

private struct ItemTile: View {
    let item: MenuBarItem
    let glyph: NSImage?
    let appIcon: NSImage?
    /// Not observed here: only the value text redraws when a reading changes, not every tile.
    let stats: SystemStats
    let isHovered: Bool
    /// Arranging: this icon stays in the menu bar (shown dimmed, dashed outline).
    var inMenuBar = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.white.opacity(inMenuBar ? (isHovered ? 0.08 : 0.0) : (isHovered ? 0.15 : 0.06)))
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.white.opacity(inMenuBar ? 0.22 : (isHovered ? 0.16 : 0.05)),
                              style: StrokeStyle(lineWidth: inMenuBar ? 1 : 0.5, dash: inMenuBar ? [3, 3] : []))
            icon
                .id(glyph != nil || item.stat != nil) // cross-fade when the live glyph replaces the fallback icon
                .transition(.opacity.animation(.easeInOut(duration: 0.25)))
                .opacity(inMenuBar && !isHovered ? 0.4 : 1)
            if glyph != nil || item.stat != nil, let appIcon {
                Image(nsImage: appIcon)
                    .resizable()
                    .frame(width: 13, height: 13)
                    .shadow(color: .black.opacity(0.6), radius: 1.5)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(3)
                    .opacity(isHovered ? 1 : 0)
            }
        }
        .frame(width: NotchModel.tile.width, height: NotchModel.tile.height)
        .scaleEffect(isHovered ? 1.07 : 1)
        .animation(.spring(response: 0.25, dampingFraction: 0.7), value: isHovered)
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: inMenuBar)
    }

    @ViewBuilder private var icon: some View {
        if let kind = item.stat {
            // Drawn natively from Tuck's own readings, laid out like Stats' mini widget
            // (small label over the value). Monospaced digits: a changing value never shifts.
            VStack(alignment: .leading, spacing: -1) {
                Text(kind.label)
                    .font(.system(size: 8, weight: .regular))
                    .foregroundStyle(.white.opacity(0.85))
                StatValue(kind: kind, stats: stats)
            }
            .fixedSize()
        } else if let glyph {
            Image(nsImage: glyph)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                // Glyphs are full icon-band height (24 pt): shown at menu bar size, the same
                // scale for every icon and every value, shrunk only if one is too wide.
                .frame(maxWidth: NotchModel.tile.width - 8, maxHeight: 24)
        } else if let symbol = SystemSymbols.symbol(for: item.axIdentifier) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.white.opacity(0.92))
        } else if let appIcon {
            Image(nsImage: appIcon)
                .resizable()
                .frame(width: 26, height: 26)
        } else {
            Image(systemName: "app.dashed").foregroundStyle(.white.opacity(0.6))
        }
    }
}

/// A button whose hover and clicks are driven by NotchWindowController's pointer tracking.
/// The notch panel never takes key focus (so it can't steal typing from your app), and SwiftUI
/// controls don't reliably get clicks in such windows — so each control reports its frame and
/// the controller hit-tests it, exactly like the icon tiles.
struct NotchButton<Label: View>: View {
    let id: String
    @ObservedObject var model: NotchModel
    let action: () -> Void
    @ViewBuilder let label: (_ hovered: Bool) -> Label
    @Environment(\.notchClip) private var clip

    var body: some View {
        label(model.hoveredControl == id)
            .contentShape(Rectangle())
            .scaleEffect(model.pressedControl == id ? 0.92 : 1)
            .animation(.spring(response: 0.2, dampingFraction: 0.7), value: model.pressedControl == id)
            .animation(.easeOut(duration: 0.12), value: model.hoveredControl == id)
            .onGeometryChange(for: CGRect.self, of: { [clip] in $0.frame(in: .global).visible(in: clip) }) { frame in
                model.controls[id] = frame.isNull ? nil : NotchModel.Control(frame: frame, action: action)
            }
            .onAppear { if let f = model.controls[id]?.frame { model.controls[id] = .init(frame: f, action: action) } }
            .onDisappear { model.controls[id] = nil }
    }
}

private struct HeaderButton: View {
    let id: String
    let symbol: String
    @ObservedObject var model: NotchModel
    let action: () -> Void

    var body: some View {
        NotchButton(id: id, model: model, action: action) { hover in
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.white.opacity(hover ? 0.95 : 0.6))
                .frame(width: 26, height: 24)
                .background(Circle().fill(.white.opacity(hover ? 0.12 : 0)))
        }
    }
}

/// A system reading. Monospaced digits so a changing value never shifts; no animated
/// transition: readings change every second, and animating them kept the panel redrawing.
private struct StatValue: View {
    let kind: StatKind
    @ObservedObject var stats: SystemStats
    var body: some View {
        Text(kind.format(stats.values[kind]))
            .font(.system(size: 14, weight: .medium).monospacedDigit())
            .foregroundStyle(.white)
    }
}

private struct LiveDot: View {
    @State private var on = false
    var body: some View {
        Circle()
            .fill(Color.green)
            .frame(width: 5, height: 5)
            .opacity(on ? 1 : 0.35)
            .onAppear { withAnimation(.easeInOut(duration: 0.9).repeatForever()) { on = true } }
            .help("Icons are live")
    }
}

private struct EmptyCard: View {
    @ObservedObject var model: NotchModel
    private var isArranging: Bool { model.isArranging }

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "tray")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(.white.opacity(0.5))
            Text(isArranging ? "No menu bar icons found" : "Nothing tucked away yet")
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(.white.opacity(0.85))
            if !isArranging {
                NotchButton(id: "empty-arrange", model: model, action: model.onArrange) { hover in
                    Text("Choose icons")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 12).padding(.vertical, 4)
                        .background(Capsule().fill(.white.opacity(hover ? 0.2 : 0.12)))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }
}

private struct PermissionCard: View {
    @ObservedObject var model: NotchModel
    let symbol: String, title: String, message: String, button: String
    let action: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.white.opacity(0.8))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12.5, weight: .semibold, design: .rounded)).foregroundStyle(.white)
                Text(message).font(.system(size: 11)).foregroundStyle(.white.opacity(0.55))
            }
            Spacer(minLength: 8)
            NotchButton(id: "permission", model: model, action: action) { hover in
                Text(button)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .padding(.horizontal, 12).padding(.vertical, 5)
                    .background(Capsule().fill(Color.accentColor.opacity(hover ? 1 : 0.85)))
                    .foregroundStyle(.white)
            }
        }
        .padding(.top, 8)
    }
}
