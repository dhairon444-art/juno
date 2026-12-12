import AppKit
import SwiftUI

// v0.10.4 (owner, 11 Dec 2026): "all the panels should be resizable". Column widths and panel heights are dragged
// with a thin divider (resize cursor on hover), kept per Mac, and put back by "Reset layout". Sizes are in layout
// points, so they hold their proportions under ⌘+ / ⌘- zoom.

@MainActor
final class PaneSizes: ObservableObject {
    static let shared = PaneSizes()
    static let key = "junoPaneSizes.v1"

    enum Pane: String, CaseIterable {
        case left, right, calendarDay, calendarDrawer, journalList, historyList
        /// v0.11: the height of Talk's voice-line area above the conversation history.
        case talkVisual
        /// v0.14: the height of the bottom panel area (layout A, under all three columns).
        case bottom
        var standard: Double {
            switch self {
            case .bottom: return 170
            case .talkVisual: return 290
            case .left, .right: return 232
            case .calendarDay: return 300
            case .calendarDrawer: return 320
            case .journalList: return 200
            case .historyList: return 380
            }
        }
        var range: ClosedRange<Double> {
            switch self {
            case .talkVisual: return 190...560
            case .bottom: return 90...420
            case .left: return 170...440
            // v0.12.1 (owner): "the right panel to work for a longer distance". It can now take most of the window;
            // the drag and columnWidths still keep the middle (voice line) at least middleMin wide.
            case .right: return 170...1800
            case .calendarDay: return 220...420
            case .calendarDrawer: return 260...440
            case .journalList: return 150...360
            case .historyList: return 260...600
            }
        }
    }
    /// A panel's body height when the owner has set one (otherwise it takes its natural height).
    static let panelRange: ClosedRange<Double> = 40...900
    /// v0.14: the columns above the bottom area keep at least this much height (the voice line and type box).
    static let aboveBottomMin: Double = 300

    /// The bottom area as drawn: its set height, giving way in a short window so the columns keep aboveBottomMin.
    func bottomHeight(total: Double) -> Double {
        max(Pane.bottom.range.lowerBound, min(width(.bottom), total - Self.aboveBottomMin))
    }

    /// The middle (the voice line's area) never gets narrower than this.
    static let middleMin: Double = 400

    @Published private(set) var widths: [String: Double] = [:]
    @Published private(set) var heights: [String: Double] = [:]

    private struct Saved: Codable { var widths: [String: Double]; var heights: [String: Double] }

    private init() {
        if let d = UserDefaults.standard.data(forKey: Self.key), let s = try? JSONDecoder().decode(Saved.self, from: d) {
            widths = s.widths.filter { k, _ in Pane(rawValue: k) != nil }
            heights = s.heights.filter { k, _ in PanelID(rawValue: k) != nil }
        }
    }

    func width(_ p: Pane) -> Double { (widths[p.rawValue] ?? p.standard).clamped(to: p.range) }
    func setWidth(_ p: Pane, _ v: Double) { widths[p.rawValue] = v.clamped(to: p.range) }

    func height(_ id: PanelID) -> Double? { heights[id.rawValue] }
    func setHeight(_ id: PanelID, _ v: Double?) { heights[id.rawValue] = v.map { $0.clamped(to: Self.panelRange) } }

    func resetWidth(_ p: Pane) { widths[p.rawValue] = nil; save() }

    /// Back to the standard sizes (part of "Reset layout").
    func reset() {
        withAnimation(.snappy(duration: 0.22)) { widths = [:]; heights = [:] }
        save()
    }

    /// Written when a drag ends, not on every frame.
    func save() {
        if let d = try? JSONEncoder().encode(Saved(widths: widths, heights: heights)) {
            UserDefaults.standard.set(d, forKey: Self.key)
        }
    }

    /// The two side columns as drawn: when the window is too narrow for both plus the middle, a right column
    /// dragged wider than standard gives way first, then both give way proportionally (never below 150) rather
    /// than squeezing the voice line.
    func columnWidths(total: Double, leftShown: Bool = true, rightShown: Bool) -> (left: Double, right: Double) {
        var l = leftShown ? width(.left) : 0
        var r = rightShown ? width(.right) : 0
        let room = total - Self.middleMin
        if rightShown, l + r > room, r > Pane.right.standard {
            r = max(Pane.right.standard, room - l)
        }
        if l + r > room, l + r > 0 {
            let k = max(0, room) / (l + r)
            l = leftShown ? max(150, l * k) : 0
            r = rightShown ? max(150, r * k) : 0
        }
        return (l, r)
    }
}

extension Comparable {
    func clamped(to r: ClosedRange<Self>) -> Self { min(max(self, r.lowerBound), r.upperBound) }
}

// MARK: - The divider

/// A thin monochrome line with a wider invisible grip. Drag to resize; double-click for the standard size.
/// `sign` is +1 when dragging right (or down) makes the pane bigger, -1 when it makes it smaller.
struct PaneDivider: View {
    enum Direction { case columns, rows }
    let direction: Direction
    var sign: Double = 1
    /// The size when the drag starts.
    let current: () -> Double
    /// The new size (the store clamps it).
    let update: (Double) -> Void
    var onEnd: () -> Void = {}
    var onDoubleClick: (() -> Void)?
    /// Draw the 1 pt line (columns); rows draw it only while hovered or dragged.
    var line = true

    @ObservedObject private var zoom = UIZoom.shared
    @State private var start: Double?
    @State private var startPointer: Double?
    @State private var hover = false
    @State private var cursorPushed = false

    var body: some View {
        let active = hover || start != nil
        let grip: CGFloat = 8
        Group {
            if direction == .columns {
                Rectangle().fill(active ? Mono.text.opacity(0.45) : (line ? Mono.line : .clear)).frame(width: 1)
                    .frame(maxHeight: .infinity)
                    .overlay { Color.clear.frame(width: grip).contentShape(Rectangle()).modifier(grabber) }
            } else {
                Rectangle().fill(active ? Mono.text.opacity(0.45) : (line ? Mono.line : .clear)).frame(height: 1)
                    .frame(maxWidth: .infinity)
                    .overlay { Color.clear.frame(height: grip).contentShape(Rectangle()).modifier(grabber) }
            }
        }
        .zIndex(2)
        .animation(.easeOut(duration: 0.12), value: active)
        .accessibilityHidden(true)
        .onDisappear { if cursorPushed { NSCursor.pop(); cursorPushed = false } }
    }

    private var grabber: Grabber {
        Grabber(direction: direction, onHover: { inside in
            hover = inside
            if inside && !cursorPushed { (direction == .columns ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push(); cursorPushed = true }
            if !inside && cursorPushed && start == nil { NSCursor.pop(); cursorPushed = false }
        }, onChanged: {
            // The pointer in window points (the event being handled) divided by the zoom gives layout points.
            // SwiftUI's own drag translation goes wrong under the zoom's scale effect.
            let p = NSApp.currentEvent?.locationInWindow ?? NSEvent.mouseLocation
            let along = direction == .columns ? Double(p.x) : -Double(p.y)   // AppKit y grows upwards
            if start == nil { start = current(); startPointer = along }
            update((start ?? 0) + sign * (along - (startPointer ?? along)) / zoom.scale)
        }, onEnded: {
            start = nil
            startPointer = nil
            onEnd()
            if !hover && cursorPushed { NSCursor.pop(); cursorPushed = false }
        }, onDoubleClick: onDoubleClick)
    }
}

private struct Grabber: ViewModifier {
    let direction: PaneDivider.Direction
    let onHover: (Bool) -> Void
    let onChanged: () -> Void
    let onEnded: () -> Void
    let onDoubleClick: (() -> Void)?

    func body(content: Content) -> some View {
        content
            .onHover(perform: onHover)
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { _ in onChanged() }
                .onEnded { _ in onEnded() })
            .simultaneousGesture(TapGesture(count: 2).onEnded { onDoubleClick?() })
            .help(onDoubleClick == nil ? "Drag to resize" : "Drag to resize; double-click for the standard size")
    }
}
