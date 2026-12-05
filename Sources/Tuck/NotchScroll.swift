import SwiftUI

/// A column that scrolls when its rows are taller than the room it gets (the activity and
/// process lists, fans and battery).
///
/// Not a SwiftUI ScrollView: in the notch panel (which never becomes key) rows inside one get no
/// onAppear or onGeometryChange, so they can't report their frames to NotchWindowController's
/// hit-testing and can't be clicked. Here the rows are only offset, and the controller hands
/// over scroll-wheel and trackpad events that land on the list (NotchModel.scrollAreas).
struct NotchScrollList<Content: View>: View {
    @ObservedObject var model: NotchModel
    var spacing: CGFloat = 3
    @ViewBuilder let content: Content
    @StateObject private var state = NotchScrollState()

    var body: some View {
        let maxOffset = state.maxOffset
        let offset = min(state.offset, maxOffset)
        VStack(alignment: .leading, spacing: spacing) { content }
            // Row highlights reach 4 pt past the column (their `.padding(.horizontal, -4)`):
            // the list does too, so they aren't cut. Room on the right for the indicator.
            .padding(.leading, 4)
            .padding(.trailing, maxOffset > 0 ? 4 + Self.indicatorRoom : 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { state.contentHeight = $0 }
            .offset(y: -offset)
            .environment(\.notchClip, state.viewport)
            // minHeight 0: otherwise the frame is never shorter than the rows, and nothing scrolls.
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
            .clipped()
            .overlay(alignment: .topTrailing) { indicator(offset: offset, maxOffset: maxOffset) }
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { [model, state] frame in
                state.viewport = frame
                model.scrollAreas[state.id] = NotchModel.ScrollArea(frame: frame) { state.scroll(by: $0) }
            }
            .onDisappear { [model, state] in model.scrollAreas[state.id] = nil }
            .padding(.horizontal, -4)
    }

    private static var indicatorRoom: CGFloat { 7 }

    /// Where the rows are, while there's more than fits.
    @ViewBuilder private func indicator(offset: CGFloat, maxOffset: CGFloat) -> some View {
        if maxOffset > 0 {
            let h = state.viewport.height
            let thumb = max(16, h * h / max(state.contentHeight, 1))
            Capsule()
                .fill(.white.opacity(0.22))
                .frame(width: 3, height: thumb)
                .offset(x: -4, y: (h - thumb) * offset / maxOffset)
        }
    }
}

@MainActor final class NotchScrollState: ObservableObject {
    /// Unique per list: a list replaced by another (switching tabs) mustn't drop the new one's area.
    let id = "scroll-\(UUID().uuidString)"
    @Published var offset: CGFloat = 0
    @Published var contentHeight: CGFloat = 0
    /// The visible part, in window (SwiftUI `.global`) coordinates.
    @Published var viewport: CGRect = .zero

    var maxOffset: CGFloat { max(0, contentHeight - viewport.height) }

    /// `dy` > 0 moves the rows down (toward the top of the list), like a scroll event's delta.
    func scroll(by dy: CGFloat) {
        let next = min(max(0, min(offset, maxOffset) - dy), maxOffset)
        if next != offset { offset = next }
    }
}

private struct NotchClipKey: EnvironmentKey {
    static let defaultValue: CGRect? = nil
}

extension EnvironmentValues {
    /// The visible part of the NotchScrollList a control sits in (window coordinates): a row
    /// scrolled out of sight must not take hovers and clicks meant for what's there now.
    var notchClip: CGRect? {
        get { self[NotchClipKey.self] }
        set { self[NotchClipKey.self] = newValue }
    }
}

extension CGRect {
    /// This frame cut to `clip`; `.null` if none of it shows.
    func visible(in clip: CGRect?) -> CGRect {
        guard let clip else { return self }
        let r = intersection(clip)
        return r.isEmpty ? .null : r
    }
}
