import AppKit
import SwiftUI
import UniformTypeIdentifiers

// v0.9: movable panels (owner, 8 Dec 2026). Everything around the voice line is a panel that can sit on the left or
// the right, be reordered by dragging, folded, removed (x) and added back from "+ Add panel". The voice line in
// the middle is fixed. The layout is saved per Mac; "Reset layout" brings back the default.

// v0.14 (owner's pick A, 12 Dec 2026): a third place, the bottom area: full width under all three columns, like a
// code editor's terminal. Its panels sit side by side; it hides when empty.
enum PanelSide: String, Codable, CaseIterable { case left, right, bottom }

/// v0.17: a struct rather than an enum, so a kept conversation map can be a panel too ("map:" + its key; several
/// at once). The fixed panels keep their names and raw values, so saved layouts load as before.
struct PanelID: RawRepresentable, Hashable, Codable, Identifiable {
    let rawValue: String
    init?(rawValue: String) {
        guard Self.fixedRaw.contains(rawValue) || (rawValue.hasPrefix(Self.keptPrefix) && rawValue.count > Self.keptPrefix.count) else { return nil }
        self.rawValue = rawValue
    }
    private init(fixed: String) { rawValue = fixed }
    static let sections = PanelID(fixed: "sections"), working = PanelID(fixed: "working"), done = PanelID(fixed: "done"),
               needs = PanelID(fixed: "needs"), day = PanelID(fixed: "day"), calendar = PanelID(fixed: "calendar"),
               habits = PanelID(fixed: "habits"), journal = PanelID(fixed: "journal"), sources = PanelID(fixed: "sources"),
               ram = PanelID(fixed: "ram"), thinking = PanelID(fixed: "thinking"), topics = PanelID(fixed: "topics"),
               models = PanelID(fixed: "models"),
               notices = PanelID(fixed: "notices")   // v0.18: Notifications (Digest)
    private static let fixedRaw: Set<String> = ["sections", "working", "done", "needs", "day", "calendar", "habits", "journal",
                                                "sources", "ram", "thinking", "topics", "models", "notices"]
    static let keptPrefix = "map:"
    /// A conversation map kept as a panel (v0.17).
    var isKeptMap: Bool { rawValue.hasPrefix(Self.keptPrefix) }
    var id: String { rawValue }
    /// v0.11: "Working on", "Needs you" and "Done" became one Tasks panel (it keeps the "working" key, so saved
    /// layouts keep its place); the old two still decode from saved layouts but are folded into it.
    /// Kept maps are not listed here: they come from History and go away when removed.
    static var allCases: [PanelID] { [.sections, .notices, .working, .topics, .models, .day, .calendar, .habits, .journal, .sources, .ram, .thinking] }
    var title: String {
        if isKeptMap { return "Map · " + (KeptMapStore.titles[rawValue] ?? "conversation") }
        switch self {
        case .sections: return "Sections"
        case .working: return "Tasks"
        case .done: return "Done"
        case .needs: return "Needs you"
        case .day: return "Day"
        case .calendar: return "Calendar"
        case .habits: return "Habits"
        case .journal: return "Today journal"
        case .sources: return "Sources"
        case .ram: return "Memory"
        case .thinking: return "Thinking log"
        case .topics: return "Conversation map"   // v0.17: the owner's rename of "Topic map"
        case .models: return "Model"
        case .notices: return "Notifications"
        default: return rawValue
        }
    }
}

final class PanelLayout: ObservableObject {
    static let shared = PanelLayout()
    static let key = "junoPanelLayout.v1"

    struct Layout: Codable, Equatable {
        var left: [PanelID]
        var right: [PanelID]
        var folded: [PanelID]
        /// v0.14: the bottom area (layouts saved before it have no key: decoded as empty).
        var bottom: [PanelID] = []

        init(left: [PanelID], right: [PanelID], folded: [PanelID], bottom: [PanelID] = []) {
            self.left = left; self.right = right; self.folded = folded; self.bottom = bottom
        }
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            left = try c.decodeIfPresent([PanelID].self, forKey: .left) ?? []
            right = try c.decodeIfPresent([PanelID].self, forKey: .right) ?? []
            folded = try c.decodeIfPresent([PanelID].self, forKey: .folded) ?? []
            bottom = try c.decodeIfPresent([PanelID].self, forKey: .bottom) ?? []
        }
    }
    /// v0.14: the wide, short panels start in the bottom area (the owner's mock: Thinking log, Topic map, Sources).
    static let standard = Layout(left: [.sections, .ram], right: [.notices, .working, .day], folded: [], bottom: [.thinking, .topics, .sources])

    @Published private(set) var layout: Layout

    /// v0.15.1 (owner, 12 Dec 2026): the toolbar's sidebar button shows and hides the LEFT column; remembered per
    /// Mac, and "Reset layout" shows it again. (The right column has no button: it shows while it holds panels.)
    static let leftShownKey = "junoLeftSidebarShown"
    @Published var leftShown: Bool = UserDefaults.standard.object(forKey: PanelLayout.leftShownKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(leftShown, forKey: Self.leftShownKey) }
    }
    func toggleLeft() { withAnimation(.snappy(duration: 0.25)) { leftShown.toggle() } }

    init() {
        var l = Self.standard
        if let d = UserDefaults.standard.data(forKey: Self.key), let saved = try? JSONDecoder().decode(Layout.self, from: d) {
            l = saved
        }
        // Each panel at most once (a hand-edited or older file can't duplicate one).
        var seen = Set<PanelID>()
        // v0.11: Needs you and Done live inside Tasks now; Tasks takes the place of the first of the three.
        for side in [\Layout.left, \Layout.right, \Layout.bottom] {
            if let i = l[keyPath: side].firstIndex(where: { [.working, .needs, .done].contains($0) }) {
                l[keyPath: side][i] = .working
            }
            l[keyPath: side].removeAll { $0 == .needs || $0 == .done }
        }
        l.folded.removeAll { $0 == .needs || $0 == .done }
        // v0.17: a kept map whose record is gone (removed elsewhere, or a drag that never landed) leaves the layout.
        let kept = KeptMapStore.savedIDs()
        for side in [\Layout.left, \Layout.right, \Layout.bottom] { l[keyPath: side].removeAll { $0.isKeptMap && !kept.contains($0.rawValue) } }
        l.left = l.left.filter { seen.insert($0).inserted }
        l.right = l.right.filter { seen.insert($0).inserted }
        l.bottom = l.bottom.filter { seen.insert($0).inserted }
        // v0.12: the Topic map arrives once on the right, under Tasks (after that it's yours to move or remove).
        if !UserDefaults.standard.bool(forKey: "junoTopicMapAdded.v1") {
            UserDefaults.standard.set(true, forKey: "junoTopicMapAdded.v1")
            if !l.left.contains(.topics) && !l.right.contains(.topics) && !l.bottom.contains(.topics) {
                if let i = l.right.firstIndex(of: .working) { l.right.insert(.topics, at: i + 1) } else { l.right.insert(.topics, at: 0) }
                if let d = try? JSONEncoder().encode(l) { UserDefaults.standard.set(d, forKey: Self.key) }
            }
        }
        // v0.14: the bottom area arrives once with the panels the owner's pick put there: the Thinking log and
        // Sources if they were hidden, and the Topic map (it moves down from its column; it wants width).
        if !UserDefaults.standard.bool(forKey: "junoBottomAreaAdded.v1") {
            UserDefaults.standard.set(true, forKey: "junoBottomAreaAdded.v1")
            if l.bottom.isEmpty {
                // (A Topic map the owner removed stays removed; panels already in a column other than the map stay.)
                let shown = { (id: PanelID) in l.left.contains(id) || l.right.contains(id) }
                for id in [PanelID.thinking, .topics, .sources] where id == .topics ? shown(id) : !shown(id) {
                    l.left.removeAll { $0 == id }; l.right.removeAll { $0 == id }
                    l.bottom.append(id)
                }
                if let d = try? JSONEncoder().encode(l) { UserDefaults.standard.set(d, forKey: Self.key) }
            }
        }
        // v0.18: Notifications arrive once at the top of the right column (after that they're yours to move or remove).
        if !UserDefaults.standard.bool(forKey: "junoNoticesAdded.v1") {
            UserDefaults.standard.set(true, forKey: "junoNoticesAdded.v1")
            if !l.left.contains(.notices) && !l.right.contains(.notices) && !l.bottom.contains(.notices) {
                l.right.insert(.notices, at: 0)
                if let d = try? JSONEncoder().encode(l) { UserDefaults.standard.set(d, forKey: Self.key) }
            }
        }
        layout = l
    }

    func panels(_ side: PanelSide) -> [PanelID] {
        switch side { case .left: return layout.left; case .right: return layout.right; case .bottom: return layout.bottom }
    }
    func side(of id: PanelID) -> PanelSide? { PanelSide.allCases.first { panels($0).contains(id) } }
    var hidden: [PanelID] { PanelID.allCases.filter { side(of: $0) == nil } }
    func isFolded(_ id: PanelID) -> Bool { layout.folded.contains(id) }

    /// Move (or add) a panel to a side, before another panel or at the end.
    func move(_ id: PanelID, to side: PanelSide, before: PanelID? = nil) {
        guard id != before else { return }
        if id.isKeptMap { MainActor.assumeIsolated { KeptMapStore.shared.ensure(id.rawValue) } }   // v0.17: a map dragged out of History
        var l = layout
        l.left.removeAll { $0 == id }
        l.right.removeAll { $0 == id }
        l.bottom.removeAll { $0 == id }
        var list = Self.list(l, side)
        if let b = before, let i = list.firstIndex(of: b) { list.insert(id, at: i) } else { list.append(id) }
        Self.setList(&l, side, list)
        set(l)
        // A panel sent to a hidden left sidebar brings the sidebar back, so it doesn't vanish.
        if side == .left && !leftShown { withAnimation(.snappy(duration: 0.25)) { leftShown = true } }
    }

    func shift(_ id: PanelID, by delta: Int) {
        guard let s = side(of: id) else { return }
        var list = panels(s)
        guard let i = list.firstIndex(of: id), list.indices.contains(i + delta) else { return }
        list.swapAt(i, i + delta)
        var l = layout
        Self.setList(&l, s, list)
        set(l)
    }

    func remove(_ id: PanelID) {
        if id.isKeptMap { MainActor.assumeIsolated { KeptMapStore.shared.forget(id.rawValue) } }   // v0.17: × forgets a kept map
        var l = layout
        l.left.removeAll { $0 == id }
        l.right.removeAll { $0 == id }
        l.bottom.removeAll { $0 == id }
        set(l)
    }

    private static func list(_ l: Layout, _ side: PanelSide) -> [PanelID] {
        switch side { case .left: return l.left; case .right: return l.right; case .bottom: return l.bottom }
    }
    private static func setList(_ l: inout Layout, _ side: PanelSide, _ list: [PanelID]) {
        switch side { case .left: l.left = list; case .right: l.right = list; case .bottom: l.bottom = list }
    }

    func toggleFold(_ id: PanelID) {
        var l = layout
        if let i = l.folded.firstIndex(of: id) { l.folded.remove(at: i) } else { l.folded.append(id) }
        set(l)
    }

    /// The standard panels, places and sizes (v0.10.4: column widths and panel heights too).
    func reset() {
        // v0.17: "Reset layout" leaves kept maps alone (each stays where it was).
        var l = Self.standard
        for side in PanelSide.allCases { for id in panels(side) where id.isKeptMap { Self.setList(&l, side, Self.list(l, side) + [id]) } }
        set(l)
        withAnimation(.snappy(duration: 0.25)) { leftShown = true }
        Task { @MainActor in PaneSizes.shared.reset() }
    }

    /// Is this panel on screen and open (for things that show elsewhere when it isn't, like the "Needs you" cards)?
    func showing(_ id: PanelID, rightVisible: Bool) -> Bool {
        guard let s = side(of: id), !isFolded(id) else { return false }
        return (s == .left && leftShown) || (s == .right && rightVisible) || s == .bottom
    }

    private func set(_ l: Layout) {
        withAnimation(.snappy(duration: 0.22)) { layout = l }
        if let d = try? JSONEncoder().encode(l) { UserDefaults.standard.set(d, forKey: Self.key) }
    }
}

// MARK: - A column of panels

struct PanelColumn: View {
    let side: PanelSide
    @ObservedObject private var layout = PanelLayout.shared
    @State private var endTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(layout.panels(side)) { id in
                        PanelCard(id: id, side: side)
                    }
                    // Drop here to put a panel at the end of this side.
                    RoundedRectangle(cornerRadius: 8)
                        .fill(endTargeted ? Mono.hover : Color.clear)
                        .overlay(alignment: .top) {
                            if endTargeted { Capsule().fill(Mono.text).frame(height: 2).padding(.horizontal, 4) }
                        }
                        .frame(height: layout.panels(side).isEmpty ? 120 : 44)
                        .overlay {
                            if layout.panels(side).isEmpty {
                                Text("Drag a panel here").font(.system(size: 11)).foregroundStyle(Mono.faint)
                            }
                        }
                        .dropDestination(for: String.self) { items, _ in
                            guard let id = items.first.flatMap(PanelID.init(rawValue:)) else { return false }
                            layout.move(id, to: side)
                            return true
                        } isTargeted: { endTargeted = $0 }
                }
                .padding(.horizontal, 8).padding(.top, 46).padding(.bottom, 4)
            }
            .noTopScrollEdge()
            AddPanelMenu(side: side).padding(.horizontal, 8).padding(.vertical, 8)
                .overlay(alignment: .top) { Rectangle().fill(Mono.line).frame(height: 1) }
        }
        .frame(maxHeight: .infinity)
        .background(Mono.surface.ignoresSafeArea())   // up under the title bar too (light mode showed a white band)
    }
}

// MARK: - The bottom area (v0.14, layout A)

/// Full width under the three columns. Its panels sit side by side and split the width evenly; the "+" at the end
/// adds a hidden panel. Its height is set from the thin line above it (ContentView).
struct BottomPanelArea: View {
    let height: Double
    @ObservedObject private var layout = PanelLayout.shared
    @State private var endTargeted = false

    var body: some View {
        let ids = layout.panels(.bottom)
        let body = max(30, height - 16 - 30)   // padding and the panel title
        HStack(alignment: .top, spacing: 6) {
            ForEach(ids) { id in
                PanelCard(id: id, side: .bottom, fill: body)
                    .frame(maxWidth: layout.isFolded(id) ? 170 : .infinity, alignment: .top)
                    .frame(maxHeight: .infinity, alignment: .top)
            }
            AddPanelMenu(side: .bottom, compact: true)
                .overlay(alignment: .leading) {
                    if endTargeted { Capsule().fill(Mono.text).frame(width: 2).offset(x: -4).padding(.vertical, 4) }
                }
                .dropDestination(for: String.self) { items, _ in
                    guard let id = items.first.flatMap(PanelID.init(rawValue:)) else { return false }
                    layout.move(id, to: .bottom)
                    return true
                } isTargeted: { endTargeted = $0 }
        }
        .padding(8)
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .background(Mono.surface)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Bottom panels")
    }
}

/// While the bottom area is empty (hidden): a thin strip along the window's bottom edge takes a dragged panel
/// and brings the area back (a line shows where it will open).
struct BottomDropStrip: View {
    @ObservedObject private var layout = PanelLayout.shared
    @State private var targeted = false
    var body: some View {
        Color.clear
            .frame(height: 8)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .overlay(alignment: .top) { if targeted { Rectangle().fill(Mono.text).frame(height: 2) } }
            .dropDestination(for: String.self) { items, _ in
                guard let id = items.first.flatMap(PanelID.init(rawValue:)) else { return false }
                layout.move(id, to: .bottom)
                return true
            } isTargeted: { targeted = $0 }
            .accessibilityHidden(true)
    }
}

/// While the right column is empty (hidden): a thin strip along the window's right edge takes a dragged panel and
/// brings the column back, like BottomDropStrip. "Move to the right" in a panel's menu does the same.
struct RightDropStrip: View {
    @ObservedObject private var layout = PanelLayout.shared
    @State private var targeted = false
    var body: some View {
        Color.clear
            .frame(width: 8)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .overlay(alignment: .trailing) { if targeted { Rectangle().fill(Mono.text).frame(width: 2) } }
            .dropDestination(for: String.self) { items, _ in
                guard let id = items.first.flatMap(PanelID.init(rawValue:)) else { return false }
                layout.move(id, to: .right)
                return true
            } isTargeted: { targeted = $0 }
            .accessibilityHidden(true)
    }
}

struct AddPanelMenu: View {
    let side: PanelSide
    /// The bottom area's narrow "+" at its end, instead of the full-width "+ Add panel".
    var compact = false
    @ObservedObject private var layout = PanelLayout.shared

    var body: some View {
        Menu {
            let hidden = layout.hidden
            if hidden.isEmpty {
                Text("Every panel is showing")
            } else {
                Section("Add to the \(side.rawValue)") {
                    ForEach(hidden) { id in
                        Button(id.title) { layout.move(id, to: side) }
                    }
                }
            }
            Divider()
            Button("Reset layout") { layout.reset() }
        } label: {
            if compact {
                Image(systemName: "plus").font(.system(size: 11, weight: .semibold)).foregroundStyle(Mono.muted)
                    .frame(width: 26).frame(maxHeight: .infinity)
                    .background(RoundedRectangle(cornerRadius: 7).strokeBorder(Mono.line, style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
                    .contentShape(Rectangle())
            } else {
                Text("+ Add panel").font(.system(size: 11.5)).foregroundStyle(Mono.muted)
                    .frame(maxWidth: .infinity).frame(height: 26)
                    .background(RoundedRectangle(cornerRadius: 7).strokeBorder(Mono.line, style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
                    .contentShape(Rectangle())
            }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .help("Add a panel to this side, or reset the layout")
        .accessibilityLabel("Add panel to the \(side.rawValue)")
    }
}

// MARK: - One panel

struct PanelCard: View {
    let id: PanelID
    let side: PanelSide
    /// In the bottom area: the body's height (the area's height less the title); the body scrolls inside it.
    var fill: Double? = nil
    @ObservedObject private var layout = PanelLayout.shared
    @EnvironmentObject var web: WebController
    @ObservedObject private var store = AssistantStore.shared
    @ObservedObject private var sizes = PaneSizes.shared
    @ObservedObject private var book = TaskBook.shared
    @ObservedObject private var notices = NoticeStore.shared   // v0.18: the "3 new" in the Notifications title
    @State private var hover = false
    @State private var targeted = false
    /// The body's natural height, where a drag starts from when no height is set yet.
    @State private var natural: Double = 80

    var body: some View {
        let folded = layout.isFolded(id)
        VStack(alignment: .leading, spacing: 0) {
            header(folded: folded)
            if !folded {
                panelBody
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .bottom) {
            // v0.10.4: drag the bottom edge to make the panel taller or shorter; double-click for its natural height.
            // (In the bottom area the area's own divider sets the height.)
            if !folded && fill == nil {
                PaneDivider(direction: .rows, sign: 1, current: { sizes.height(id) ?? natural },
                            update: { sizes.setHeight(id, $0) }, onEnd: sizes.save,
                            onDoubleClick: { sizes.setHeight(id, nil); sizes.save() }, line: false)
                    .padding(.horizontal, 9)
                    .padding(.bottom, 4)   // the whole grip inside the card: the next card covers the gap below it
            }
        }
        .panelFrame()   // v0.16: the theme's frame (Atomic: double rule and brackets; Grid: corner ticks)
        .overlay(alignment: .top) {
            // Where a dragged panel will land: above this one.
            if targeted && side != .bottom { Capsule().fill(Mono.text).frame(height: 2).offset(y: -4).padding(.horizontal, 4) }
        }
        .overlay(alignment: .leading) {
            // In the bottom area a dragged panel lands to the left of this one.
            if targeted && side == .bottom { Capsule().fill(Mono.text).frame(width: 2).offset(x: -4).padding(.vertical, 4) }
        }
        .onHover { hover = $0 }
        .dropDestination(for: String.self) { items, _ in
            guard let moved = items.first.flatMap(PanelID.init(rawValue:)) else { return false }
            layout.move(moved, to: side, before: id)
            return true
        } isTargeted: { targeted = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(id.title + " panel")
    }

    @ViewBuilder private var panelBody: some View {
        if id == .topics, let fill {
            // v0.14: in the bottom area the map and its topic list sit side by side (the area is wide and short).
            TopicMapPanel(height: max(60, fill - 10), sideBySide: true)
                .padding(.horizontal, 10).padding(.bottom, 10)
        } else if let fill {
            ScrollView { PanelContent(id: id).padding(.horizontal, id == .sections ? 2 : 10).padding(.bottom, 10) }
                .frame(height: max(30, fill))
                .clipped()
        } else if id == .topics {
            // v0.12: the map fills the panel's height (its own web view and list scroll inside).
            TopicMapPanel(height: sizes.height(id) ?? 380)
                .padding(.horizontal, 10).padding(.bottom, 10)
                .onAppear { natural = 390 }
        } else {
            plainBody
        }
    }

    @ViewBuilder private var plainBody: some View {
        let content = PanelContent(id: id)
            .padding(.horizontal, id == .sections ? 2 : 10).padding(.bottom, 10)
        if let h = sizes.height(id) {
            ScrollView { content }
                .frame(height: h)
                .clipped()
        } else {
            content
                .background(GeometryReader { g in
                    Color.clear
                        .onAppear { natural = Double(g.size.height) }
                        .onChange(of: g.size.height) { _, v in natural = Double(v) }
                })
        }
    }

    private func header(folded: Bool) -> some View {
        let list = layout.panels(side)
        let i = list.firstIndex(of: id) ?? 0
        let others = PanelSide.allCases.filter { $0 != side }
        let across = side == .bottom   // the bottom area runs left to right
        return HStack(spacing: 4) {
            Button { layout.toggleFold(id) } label: {
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                    .rotationEffect(.degrees(folded ? -90 : 0))
                    .foregroundStyle(Mono.muted).frame(width: 18, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(folded ? "Unfold" : "Fold")
            .accessibilityLabel(folded ? "Unfold \(id.title)" : "Fold \(id.title)")
            PanelTitleText(title: id.title).lineLimit(1).fixedSize()
            Spacer(minLength: 4)
            if let c = count {
                // v0.18.1: in a narrow column (Atomic's wide title band) "5 new" shortens to "5" instead of "…".
                ViewThatFits(in: .horizontal) {
                    Text(c).fixedSize()
                    Text(c.split(separator: " ").first.map(String.init) ?? c).fixedSize()
                }
                .font(.system(size: 10.5).monospacedDigit()).foregroundStyle(Mono.muted)
                .help(c)
            }
            Menu {
                if id.isKeptMap { KeptMapMenuItems(id: id) }   // v0.17: Open in History, Continue in Talk, Switch view
                ForEach(others, id: \.self) { o in Button("Move to the \(o.rawValue)") { layout.move(id, to: o) } }
                if i > 0 { Button(across ? "Move left" : "Move up") { layout.shift(id, by: -1) } }
                if i < list.count - 1 { Button(across ? "Move right" : "Move down") { layout.shift(id, by: 1) } }
                Button(folded ? "Unfold" : "Fold") { layout.toggleFold(id) }
                Divider()
                Button("Remove") { layout.remove(id) }
                Button("Reset layout") { layout.reset() }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 10, weight: .semibold)).foregroundStyle(Mono.muted)
                    .frame(width: 20, height: 22).contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .opacity(hover ? 1 : 0.001)
            .help("Move, fold or remove")
            .accessibilityLabel("More for \(id.title)")
            Button { layout.remove(id) } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(Mono.muted)
                    .frame(width: 20, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(hover ? 1 : 0.001)
            .help(id.isKeptMap ? "Remove this kept map" : "Remove (add it back from + Add panel)")
            .accessibilityLabel("Remove \(id.title)")
        }
        .padding(.leading, 2).padding(.trailing, 4).frame(height: 30)
        .panelHeaderStyle()
        .contentShape(Rectangle())
        .draggable(id.rawValue) {
            Text(id.title).font(.system(size: 11.5, weight: .semibold)).padding(.horizontal, 10).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 7).fill(Mono.raised))
        }
    }

    /// The small figure on the right of a panel's title.
    private var count: String? {
        let model = WorkModel(web: web, store: store)
        switch id {
        case .working:
            let book = TaskBook.shared
            return book.needsCount > 0 ? "\(book.needsCount) needs you" : (book.runningCount > 0 ? "\(book.runningCount) running" : nil)
        case .done: return model.done.isEmpty ? nil : "\(model.done.count)"
        case .notices:
            let n = NoticeStore.shared.newCount, h = NoticeStore.shared.held.count
            return n > 0 ? "\(n) new" : (h > 0 ? "\(h) held" : nil)
        case .needs: return model.needs > 0 ? "\(model.needs)" : nil
        case .sources:
            let n = web.turns.last(where: { !$0.sources.isEmpty })?.sources.count ?? 0
            return n > 0 ? "\(n)" : nil
        default: return nil
        }
    }
}

// MARK: - What each panel shows

struct PanelContent: View {
    let id: PanelID
    @EnvironmentObject var web: WebController
    @ObservedObject private var store = AssistantStore.shared

    var body: some View {
        let model = WorkModel(web: web, store: store)
        VStack(alignment: .leading, spacing: 6) {
            switch id {
            case .sections: SectionsList()
            case .working:
                TasksHome()
            case .done:
                if model.done.isEmpty { empty("Nothing finished yet.") }
                ForEach(model.done) { WorkCardView(card: $0) }
            case .needs:
                NeedsYouList()
                if model.needs == 0 { empty("Nothing needs you.") }
            case .day: DaySummary()
            case .calendar: TodayEvents()
            case .habits: HabitsMini()
            case .journal: JournalToday()
            case .sources: SourcesList()
            case .ram: RAMMeter(label: false)
            case .thinking: ThinkingLog()
            case .topics: EmptyView()   // drawn by PanelCard (TopicMapPanel)
            case .models: ModelPanel()   // v0.15: who answers (Auto or a pinned brain from the Brain map)
            case .notices: NoticesPanel()   // v0.18: Notifications, the owner's pick B (Digest)
            default: if id.isKeptMap { KeptMapPanelBody(id: id) }   // v0.17: a conversation map kept from History
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func empty(_ s: String) -> some View {
        Text(s).font(.system(size: 11.5)).foregroundStyle(Mono.muted).fixedSize(horizontal: false, vertical: true)
    }
}

/// The section list (it used to be the fixed left sidebar).
struct SectionsList: View {
    @EnvironmentObject var ui: UIState
    @EnvironmentObject var web: WebController
    @ObservedObject private var store = AssistantStore.shared
    @ObservedObject private var book = TaskBook.shared

    private var main: [(Tab, String, String)] {
        [(.talk, "waveform", "Talk (⌘1)"), (.day, "checklist", "Day (⌘2)"), (.calendar, "calendar", "Calendar (⌘3)"),
         (.tasks, "list.bullet", "What Juno is doing and what she needs from you"),
         (.journal, "book.closed", "Journal (⌘4)"), (.history, "clock.arrow.circlepath", "History: every conversation in full (⌘5)")]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(main, id: \.0) { tab, symbol, help in
                SidebarRow(title: tab.rawValue, symbol: symbol, selected: ui.tab == tab, help: help,
                           count: tab == .tasks ? book.needsCount + book.runningCount : nil) { ui.tab = tab }
            }
            Rectangle().fill(Mono.line).frame(height: 1).padding(.vertical, 6).padding(.horizontal, 6)
            SidebarRow(title: "How \(AssistantName.current) works", symbol: "slider.horizontal.3", selected: ui.tab == .how,
                       help: "Her rules and habits in plain words; change them here or by voice") { ui.tab = .how }
            SidebarRow(title: "Connections", symbol: "point.3.connected.trianglepath.dotted", selected: ui.tab == .connections,
                       help: "Calendar, Reminders, your vault, the microphone and the other things Juno uses") { ui.tab = .connections }
            SidebarRow(title: "Settings", symbol: "gearshape", selected: false, help: "Settings (⌘,)") { AppActions.openSettings(.general) }
        }
    }
}

struct TodayEvents: View {
    @ObservedObject private var store = AssistantStore.shared
    var body: some View {
        let today = store.events.filter { Calendar.current.isDateInToday($0.start) }
        VStack(alignment: .leading, spacing: 4) {
            if today.isEmpty {
                Text("Nothing in the calendar today.").font(.system(size: 11.5)).foregroundStyle(Mono.muted)
            }
            ForEach(today) { e in
                HStack(alignment: .firstTextBaseline) {
                    Text(e.title).font(.system(size: 11.5)).lineLimit(2)
                    Spacer(minLength: 6)
                    Text(e.allDay ? "all day" : e.start.formatted(date: .omitted, time: .shortened))
                        .font(.system(size: 10.5).monospacedDigit()).foregroundStyle(Mono.muted)
                }
            }
        }
    }
}

struct HabitsMini: View {
    @EnvironmentObject var web: WebController
    @State private var local: [HabitInfo] = []
    var body: some View {
        let habits = web.habits.isEmpty ? local : web.habits
        VStack(alignment: .leading, spacing: 5) {
            if habits.isEmpty {
                Text("No habits yet. Say \"track my run three times a week\".").font(.system(size: 11.5)).foregroundStyle(Mono.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(habits) { h in
                HStack(spacing: 6) {
                    Text(h.name).font(.system(size: 11.5)).lineLimit(1)
                    Spacer(minLength: 4)
                    HStack(spacing: 3) {
                        ForEach(0..<7, id: \.self) { i in
                            let done = i < h.week.count && h.week[i]
                            RoundedRectangle(cornerRadius: 2).fill(done ? Mono.text : Color.clear)
                                .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(done ? Mono.text : Mono.line))
                                .frame(width: 9, height: 9)
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(h.name): \(h.week.filter { $0 }.count) this week, \(h.streak)-day streak")
                }
            }
        }
        .onAppear { local = HabitInfo.loadSaved() }
    }
}

struct JournalToday: View {
    @State private var text = ""
    private var url: URL {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy/MM/yyyy-MM-dd"
        return JournalView.root.appendingPathComponent(f.string(from: Date()) + ".md")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(text.isEmpty ? "Today's journal starts with today's first conversation." : text)
                .font(.system(size: 11.5)).foregroundStyle(text.isEmpty ? Mono.muted : Mono.text)
                .lineLimit(12).fixedSize(horizontal: false, vertical: true)
            if !text.isEmpty {
                Button("Open") { NSWorkspace.shared.open(url) }.buttonStyle(.link).font(.system(size: 11))
            }
        }
        .onAppear(perform: load)
        .onReceive(NotificationCenter.default.publisher(for: .junoFiled)) { _ in load() }
    }
    private func load() {
        let s = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        text = JournalView.body(s)
            .replacingOccurrences(of: #"(?m)^#+\s*"#, with: "", options: .regularExpression)   // headings
            .replacingOccurrences(of: #"(\*\*|__|(?<![A-Za-z0-9])[_*]|[_*](?![A-Za-z0-9]))"#, with: "", options: .regularExpression)   // emphasis marks
    }
}

struct SourcesList: View {
    @EnvironmentObject var web: WebController
    var body: some View {
        let sources = web.turns.last(where: { !$0.sources.isEmpty })?.sources ?? []
        VStack(alignment: .leading, spacing: 4) {
            if sources.isEmpty {
                Text("Pages \(AssistantName.current) reads or cites show here.").font(.system(size: 11.5)).foregroundStyle(Mono.muted)
            }
            ForEach(Array(sources.enumerated()), id: \.element.id) { i, s in
                Link(destination: s.url) {
                    HStack(spacing: 6) {
                        Text("\(i + 1)").font(.system(size: 10, weight: .bold).monospacedDigit()).foregroundStyle(Mono.muted)
                        Text(s.host).font(.system(size: 11.5)).lineLimit(1)
                    }
                }
                .help(s.title)
                .accessibilityLabel("Source \(i + 1): \(s.title). Opens in your browser.")
            }
        }
    }
}

/// The last few steps of the conversation trace, one line each (the full trace goes to the session note).
struct ThinkingLog: View {
    @EnvironmentObject var web: WebController
    var body: some View {
        let items = Array(web.trace.suffix(12))
        VStack(alignment: .leading, spacing: 3) {
            if items.isEmpty {
                Text("What \(AssistantName.current) hears, calls and finds shows here while she works.")
                    .font(.system(size: 11.5)).foregroundStyle(Mono.muted).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(items) { t in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(t.time.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute().second()))
                        .foregroundStyle(Mono.faint)
                    Text(t.text.trimmingCharacters(in: .whitespacesAndNewlines))   // v0.17.1: plain words, no kind prefix
                        .foregroundStyle(Mono.muted).lineLimit(2)
                }
                .font(.system(size: 10.5, design: .monospaced))
            }
        }
        .textSelection(.enabled)
    }
}


extension View {
    /// macOS 26 and later draw a scroll edge under the title bar; in light mode it showed as a rule across the
    /// top panel of each side column. The columns have no title bar content to separate.
    @ViewBuilder func noTopScrollEdge() -> some View {
        if #available(macOS 26, *) { scrollEdgeEffectHidden(true, for: .top) } else { self }
    }
}
