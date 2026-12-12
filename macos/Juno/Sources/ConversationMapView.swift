import AppKit
import Combine
import SwiftUI

// v0.17 Conversation map in History (owner's picks, 12 Dec 2026): layout A (outline and map side by side, hover sync,
// suggested-next cards along the bottom) drawn natively in SwiftUI, replacing the Mermaid map. A switch above it
// offers four more views of the same talk: Tiles (each topic opens in place into its ordered thread, with links to
// earlier talks), Why / How (a 5 Whys chain up, how-steps down), Table (one tab per comparison, with sources) and
// Timeline. Clicking a topic continues the talk in Talk; right-click any box for Ask why, Ask how or Continue.
// Colours are the theme's (Mono tokens), so Mono, Atomic and Grid all apply.

enum CMView: String, CaseIterable, Identifiable {
    case tiles, map, whyhow, table, timeline
    var id: String { rawValue }
    var name: String {
        switch self {
        case .tiles: return "Tiles"
        case .map: return "Map"
        case .whyhow: return "Why / How"
        case .table: return "Table"
        case .timeline: return "Timeline"
        }
    }
    var hint: String {
        switch self {
        case .tiles: return "click a tile to open it, click a step to continue from there"
        case .map: return "hover a row or a box, click to continue in Talk"
        case .whyhow: return "up is why, down is how; right-click any box"
        case .table: return "options as rows, what was weighed as columns"
        case .timeline: return "the talk in the order it went"
        }
    }
}

// MARK: - Continue in Talk

/// Sends a topic (or a suggested question) to Talk. The talk continues in the same note, so Juno has its earlier
/// turns; the topic's facts go with the first line. A chip in Talk says what is being continued.
@MainActor
final class ConversationTalk: ObservableObject {
    static let shared = ConversationTalk()
    @Published var chip: String?
    private var waiting: AnyCancellable?
    private var ending: AnyCancellable?

    func continueTopic(_ m: ConversationMap, _ id: String, web: WebController) {
        guard let t = m.topics[id] else { return }
        let facts = m.facts(id)
        var text = "Let's carry on with \(t.label.prefix(1).lowercased() + t.label.dropFirst())"
        if let d = m.date { text += " from our talk on \(CMText.day(d))" }
        text += "."
        if !facts.isEmpty { text += " Earlier: " + facts.joined(separator: "; ") + "." }
        if !t.covered { text = "Tell me about \(t.label.prefix(1).lowercased() + t.label.dropFirst())." }
        send(text, chip: "Continuing: \(t.label) · \(CMText.day(m.date))", note: m.note, web: web)
    }

    func ask(_ q: String, _ m: ConversationMap, web: WebController, about: String? = nil) {
        send(q, chip: "Continuing: \(about ?? CMText.short(q, 40)) · \(CMText.day(m.date))", note: m.note, web: web)
    }

    /// The whole talk, from where it ended.
    func continueTalk(_ m: ConversationMap, web: WebController) {
        let open = m.open.prefix(2).map(\.label)
        send("Let's carry on from our talk on \(CMText.day(m.date))." + (open.isEmpty ? "" : " Still open: " + open.joined(separator: ", ") + "."),
             chip: "Continuing: talk of \(CMText.dayTime(m.date))", note: m.note, web: web)
    }

    func askWhy(_ text: String, _ m: ConversationMap, web: WebController) {
        ask("Why does \"\(text)\" matter for me? Take it one step up.", m, web: web, about: text)
    }
    func askHow(_ text: String, _ m: ConversationMap, web: WebController) {
        ask("How do I go about \"\(text)\"? Give me the next concrete steps.", m, web: web, about: text)
    }

    private func send(_ text: String, chip: String, note: URL, web: WebController) {
        self.chip = chip
        AppActions.showTalk()
        watchEnd(web)
        if web.live { web.say(text); return }
        web.start(resume: note.path)
        waiting = web.$live.filter { $0 }.first().sink { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { web.say(text) }
            self?.waiting = nil
        }
    }

    /// The chip goes when the talk ends.
    private func watchEnd(_ web: WebController) {
        ending = web.$live.removeDuplicates().dropFirst().filter { !$0 }.first().sink { [weak self] _ in
            self?.chip = nil; self?.ending = nil
        }
    }
}

/// In Talk: "Continuing: Employment market · 12 Dec".
struct ContinuingChip: View {
    @ObservedObject private var talk = ConversationTalk.shared
    var body: some View {
        if let c = talk.chip {
            HStack(spacing: 6) {
                Image(systemName: "arrow.turn.down.right").font(.system(size: 9.5, weight: .semibold))
                Text(c).font(.system(size: 11)).lineLimit(1)
                Button { talk.chip = nil } label: { Image(systemName: "xmark").font(.system(size: 8, weight: .bold)) }
                    .buttonStyle(.plain).foregroundStyle(Mono.muted).help("Hide")
            }
            .foregroundStyle(Mono.text)
            .padding(.horizontal, 10).frame(height: 24)
            .background(Capsule().fill(Mono.raised))
            .overlay(Capsule().strokeBorder(Mono.line))
            .transition(.opacity.combined(with: .move(edge: .top)))
            .accessibilityElement(children: .combine)
        }
    }
}

// MARK: - Small shared pieces

struct CMSectionHeading: View {
    let title: String
    var note: String = ""
    var body: some View {
        HStack(spacing: 8) {
            Text(title.uppercased()).font(.system(size: 10.5, weight: .semibold)).kerning(1.1).foregroundStyle(Mono.muted)
                .fixedSize()
            if !note.isEmpty { Text("· " + note).font(.system(size: 11)).foregroundStyle(Mono.faint).lineLimit(1) }
            Rectangle().fill(Mono.line).frame(height: 1)
        }
        .accessibilityAddTraits(.isHeader)
    }
}

struct CMFigure: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 10.5).monospacedDigit()).foregroundStyle(Mono.text)
            .padding(.horizontal, 6).frame(height: 18)
            .background(RoundedRectangle(cornerRadius: 4).fill(Mono.raised))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Mono.line))
            .fixedSize()
    }
}

/// "↗ Fri 27 Nov 16:31 · Sydney job market…": opens that earlier talk in History; hover shows its recap.
struct CMPastLink: View {
    let info: CMNoteInfo
    @ObservedObject private var history = HistoryStore.shared
    @State private var hover = false
    var body: some View {
        let title = history.entries.first { $0.note.url == info.url }.map { history.title($0) } ?? info.url.deletingPathExtension().lastPathComponent
        Button { history.focus = info.url } label: {
            HStack(spacing: 5) {
                Image(systemName: "arrow.up.right").font(.system(size: 8.5, weight: .semibold))
                Text(CMText.dayTime(info.date)).monospacedDigit()
                Text("·").foregroundStyle(Mono.faint)
                Text(title).lineLimit(1)
            }
            .font(.system(size: 10.5)).foregroundStyle(hover ? Mono.text : Mono.muted)
            .padding(.horizontal, 7).frame(height: 20)
            .background(RoundedRectangle(cornerRadius: 5).fill(hover ? Mono.hover : Mono.raised))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("What you talked about then: \(info.recap)")
        .accessibilityLabel("Earlier talk, \(CMText.dayTime(info.date)): \(title)")
    }
}

/// The right-click menu every box shares.
struct CMBoxMenu: View {
    let text: String
    let map: ConversationMap
    var topicID: String?
    @EnvironmentObject var web: WebController
    var body: some View {
        Button("Ask why") { ConversationTalk.shared.askWhy(text, map, web: web) }
        Button("Ask how") { ConversationTalk.shared.askHow(text, map, web: web) }
        Divider()
        Button("Continue in Talk") {
            if let topicID { ConversationTalk.shared.continueTopic(map, topicID, web: web) }
            else { ConversationTalk.shared.ask(text, map, web: web) }
        }
    }
}

// MARK: - The section in History

struct ConversationMapSection: View {
    let map: ConversationMap
    let title: String
    @EnvironmentObject var web: WebController
    @AppStorage("junoConversationMapView") private var stored = CMView.map.rawValue
    @ObservedObject private var kept = KeptMapStore.shared

    var body: some View {
        let view = CMView(rawValue: stored) ?? .map
        VStack(alignment: .leading, spacing: 14) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    CMSectionHeading(title: view == .whyhow ? "Conversation map · Why and how" : "Conversation map", note: view.hint)
                        .frame(minWidth: 260)
                    switcher(view)
                }
                VStack(alignment: .leading, spacing: 8) {
                    CMSectionHeading(title: "Conversation map")
                    switcher(view)
                }
            }
            content(view)
                .id(view)
                .transition(.opacity)
            keepRow
        }
        .animation(.easeOut(duration: 0.18), value: stored)
    }

    private func switcher(_ current: CMView) -> some View {
        HStack(spacing: 0) {
            ForEach(CMView.allCases) { v in
                Button { stored = v.rawValue } label: {
                    Text(v.name).font(.system(size: 11.5, weight: current == v ? .medium : .regular))
                        .foregroundStyle(current == v ? Mono.text : Mono.muted)
                        .padding(.horizontal, 10).frame(height: 24)
                        .background(RoundedRectangle(cornerRadius: 5).fill(current == v ? Mono.raised : .clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(current == v ? .isSelected : [])
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 7).strokeBorder(Mono.line))
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Conversation map view")
    }

    @ViewBuilder private func content(_ v: CMView) -> some View {
        switch v {
        case .map: CMOutlineAndMap(map: map)
        case .tiles: CMTilesView(map: map)
        case .whyhow: CMWhyHowView(map: map)
        case .table: CMTableView(map: map)
        case .timeline: CMTimelineView(map: map)
        }
    }

    /// Drag the map out by its handle into a panel column, or keep it with one click (it lands on the right).
    private var keepRow: some View {
        let already = kept.maps.first { $0.notePath == map.note.path }
        return HStack(spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "line.3.horizontal").font(.system(size: 10, weight: .semibold))
                Text(already == nil ? "Drag the map to a panel column, or" : "Kept as a panel")
            }
            .font(.system(size: 11)).foregroundStyle(Mono.muted)
            .padding(.horizontal, 8).frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 6).fill(Mono.raised))
            .draggable(KeptMapStore.shared.pendingID(for: map, title: title, view: stored)) {
                CMDragPreview(map: map, title: title)
            }
            .help("Drag into the left column (or the right column and bottom area in Talk) to keep this map as a panel")
            if already == nil {
                Button("Keep as panel") { KeptMapStore.shared.keep(map, title: title, view: stored) }
                    .buttonStyle(.plain).font(.system(size: 11, weight: .medium)).foregroundStyle(Mono.bg)
                    .padding(.horizontal, 9).frame(height: 24)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Mono.text))
            } else if let already {
                Button("Remove panel") { PanelLayout.shared.remove(already.panelID) }
                    .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Mono.muted)
            }
            Spacer()
        }
    }
}

struct CMDragPreview: View {
    let map: ConversationMap
    let title: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Map · " + title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
            Text(CMText.dayTime(map.date) + " · \(map.covered.count) topics").font(.system(size: 10.5)).foregroundStyle(Mono.muted)
        }
        .padding(10).frame(width: 240, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9).fill(Mono.bg))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Mono.line))
        .rotationEffect(.degrees(-2))
    }
}

// MARK: - Layout A: outline and map side by side

struct CMOutlineAndMap: View {
    let map: ConversationMap
    var compact = false
    @State private var hovered: String?
    @State private var appeared = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(Array(map.roots.enumerated()), id: \.element) { i, r in
                if map.roots.count > 1 {
                    Text("\(i + 1) · \(map.topics[r]?.label ?? "")").font(.system(size: 12, weight: .semibold)).foregroundStyle(Mono.text)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 18) {
                        CMOutline(map: map, root: r, hovered: $hovered, last: i == map.roots.count - 1)
                            .frame(width: 330, alignment: .topLeading)
                        Rectangle().fill(Mono.line).frame(width: 1)
                        CMTree(map: map, root: r, hovered: $hovered)
                            .frame(minWidth: 460, maxWidth: .infinity, alignment: .leading)
                    }
                    VStack(alignment: .leading, spacing: 14) {
                        CMOutline(map: map, root: r, hovered: $hovered, last: i == map.roots.count - 1)
                        ScrollView(.horizontal) { CMTree(map: map, root: r, hovered: $hovered) }
                    }
                }
            }
            if !compact { CMSuggestedNext(map: map) }
        }
    }
}

struct CMOutline: View {
    let map: ConversationMap
    let root: String
    @Binding var hovered: String?
    var last = true
    @EnvironmentObject var web: WebController
    @State private var shown = false

    var body: some View {
        let rows = map.outline(root: root)
        let talked = rows.filter(\.covered)
        let open = rows.filter { !$0.covered }
        VStack(alignment: .leading, spacing: 4) {
            Text("TALKED ABOUT").font(.system(size: 10, weight: .semibold)).kerning(1).foregroundStyle(Mono.muted).padding(.bottom, 2)
            ForEach(Array(talked.enumerated()), id: \.element.id) { i, t in
                row(t).opacity(shown ? 1 : 0).offset(y: shown ? 0 : 8)
                    .animation(.easeOut(duration: 0.22).delay(Double(i) * 0.03), value: shown)
            }
            if !open.isEmpty || (last && map.unanswered != nil) {
                Text("STILL OPEN").font(.system(size: 10, weight: .semibold)).kerning(1).foregroundStyle(Mono.muted).padding(.top, 12).padding(.bottom, 2)
                ForEach(open) { t in row(t) }
                if last, let u = map.unanswered {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Circle().strokeBorder(Mono.muted, lineWidth: 1).frame(width: 7, height: 7).frame(width: 14)
                            Text(CMText.short(u.text, 60)).font(.system(size: 12.5)).foregroundStyle(Mono.muted).lineLimit(2)
                            Spacer(minLength: 4)
                            Text(u.time).font(.system(size: 10.5).monospacedDigit()).foregroundStyle(Mono.faint)
                        }
                        Text("Asked, not on the map yet").font(.system(size: 11)).foregroundStyle(Mono.faint).padding(.leading, 20)
                    }
                    .padding(.vertical, 3)
                }
            }
        }
        .onAppear { shown = true }
    }

    private func row(_ t: CMTopic) -> some View {
        let on = hovered == t.id
        let sub = t.depth >= 2
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Group {
                    if !t.covered { Circle().strokeBorder(Mono.muted, lineWidth: 1).frame(width: 7, height: 7) }
                    else if sub { Circle().fill(Mono.faint).frame(width: 3, height: 3) }
                    else { Circle().fill(Mono.muted).frame(width: 7, height: 7) }
                }
                .frame(width: 14)
                Text(t.label).font(.system(size: sub ? 12 : 12.5, weight: t.depth == 0 ? .medium : .regular))
                    .foregroundStyle(t.covered ? Mono.text : Mono.muted).lineLimit(1)
                Spacer(minLength: 4)
                if sub, !t.key.isEmpty { CMFigure(text: t.key) }
                else if let tm = t.time { Text(tm).font(.system(size: 10.5).monospacedDigit()).foregroundStyle(Mono.faint) }
            }
            if !sub, let r = t.reason ?? (t.covered ? nil : (t.openQuestions.first ?? "still open")) {
                Text((t.covered ? "→ " : "") + r).font(.system(size: 11)).foregroundStyle(Mono.muted).lineLimit(2).padding(.leading, 20)
            }
        }
        .padding(.leading, CGFloat(max(0, min(t.depth, 3) - 0)) * 12)
        .padding(.vertical, 4).padding(.horizontal, 6)
        .background(RoundedRectangle(cornerRadius: 7).fill(on ? Mono.hover : .clear))
        .contentShape(Rectangle())
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hovered = h ? t.id : (hovered == t.id ? nil : hovered) } }
        .onTapGesture { ConversationTalk.shared.continueTopic(map, t.id, web: web) }
        .contextMenu { CMBoxMenu(text: t.label, map: map, topicID: t.id) }
        .help(t.covered ? "Click to continue this in Talk" : "Click to ask about this in Talk")
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Continues the talk from this topic")
    }
}

/// A tidy left-to-right tree: boxes fade in, then the lines draw from parent to child.
struct CMTree: View {
    let map: ConversationMap
    let root: String
    @Binding var hovered: String?
    var boxW: CGFloat = 176
    var boxH: CGFloat = 46
    var gapX: CGFloat = 46
    var gapY: CGFloat = 12
    var compact = false
    var onOpen: (() -> Void)? = nil
    @EnvironmentObject var web: WebController
    @State private var drawn: CGFloat = 0
    @State private var boxes = false

    struct Placed { let id: String; let rect: CGRect }

    private func layout() -> (placed: [Placed], size: CGSize) {
        var placed: [String: CGRect] = [:]
        var nextY: CGFloat = 0
        func place(_ k: String, _ depth: Int) -> CGFloat {
            let kids = map.topics[k]?.children ?? []
            let y: CGFloat
            if kids.isEmpty {
                y = nextY; nextY += boxH + gapY
            } else {
                let ys = kids.map { place($0, depth + 1) }
                y = ((ys.first ?? 0) + (ys.last ?? 0)) / 2
            }
            placed[k] = CGRect(x: CGFloat(depth) * (boxW + gapX), y: y, width: boxW, height: boxH)
            return y
        }
        _ = place(root, 0)
        let list = map.outline(root: root).compactMap { t in placed[t.id].map { Placed(id: t.id, rect: $0) } }
        let w = (list.map(\.rect.maxX).max() ?? boxW)
        let h = max(boxH, nextY - gapY)
        return (list, CGSize(width: w, height: h))
    }

    var body: some View {
        let (placed, size) = layout()
        let rects = Dictionary(uniqueKeysWithValues: placed.map { ($0.id, $0.rect) })
        ZStack(alignment: .topLeading) {
            CMLinks(segments: placed.compactMap { p in
                guard let par = map.topics[p.id]?.parent, let pr = rects[par] else { return nil }
                return (CGPoint(x: pr.maxX, y: pr.midY), CGPoint(x: p.rect.minX, y: p.rect.midY), map.topics[p.id]?.covered ?? false)
            })
            .trim(from: 0, to: drawn)
            .stroke(Mono.faint, style: StrokeStyle(lineWidth: 1, lineCap: .round))
            CMLinks(segments: placed.compactMap { p in
                guard let par = map.topics[p.id]?.parent, let pr = rects[par], !(map.topics[p.id]?.covered ?? true) else { return nil }
                return (CGPoint(x: pr.maxX, y: pr.midY), CGPoint(x: p.rect.minX, y: p.rect.midY), false)
            })
            .stroke(Mono.bg, style: StrokeStyle(lineWidth: 1.2, dash: [3, 3]))
            ForEach(placed, id: \.id) { p in
                if let t = map.topics[p.id] {
                    box(t).frame(width: p.rect.width, height: p.rect.height)
                        .offset(x: p.rect.minX, y: p.rect.minY)
                        .opacity(boxes ? 1 : 0)
                }
            }
            if !compact, let h = hovered, let t = map.topics[h], let r = rects[h], t.covered {
                CMHoverCard(map: map, topic: t, hovered: $hovered)
                    .offset(x: min(r.minX - 40, max(0, size.width - 300)), y: r.maxY + 6)
                    .zIndex(5)
                    .transition(.opacity)
            }
        }
        .frame(width: size.width, height: size.height + (compact ? 0 : max(0, 240 - size.height)), alignment: .topLeading)
        .padding(.vertical, compact ? 0 : 8)
        .onAppear {
            withAnimation(.easeOut(duration: 0.18)) { boxes = true }
            withAnimation(.easeOut(duration: 0.22).delay(0.12)) { drawn = 1 }
        }
    }

    private func box(_ t: CMTopic) -> some View {
        let on = hovered == t.id
        let isRoot = t.parent == nil
        let sub = t.covered ? [t.time, t.key.isEmpty ? (t.details.isEmpty ? nil : "\(t.details.count) fact\(t.details.count == 1 ? "" : "s")") : t.key].compactMap { $0 }.joined(separator: " · ")
                            : "still open"
        return VStack(alignment: .leading, spacing: 1) {
            Text(t.label).font(.system(size: compact ? 11 : 12.5, weight: isRoot ? .semibold : .regular)).lineLimit(1)
                .foregroundStyle(isRoot ? Mono.bg : (t.covered ? Mono.text : Mono.muted))
            if !compact { Text(sub).font(.system(size: 10.5).monospacedDigit()).foregroundStyle(isRoot ? Mono.bg.opacity(0.75) : Mono.muted).lineLimit(1) }
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(isRoot ? Mono.text : (on ? Mono.hover : Mono.surface)))
        .overlay {
            if t.covered {
                RoundedRectangle(cornerRadius: 8).strokeBorder(on ? Mono.text : Mono.line, lineWidth: on ? 1.5 : 1)
            } else {
                RoundedRectangle(cornerRadius: 8).strokeBorder(Mono.muted, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }
        }
        .scaleEffect(on && !compact ? 1.015 : 1)
        .contentShape(Rectangle())
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hovered = h ? t.id : (hovered == t.id ? nil : hovered) } }
        .onTapGesture {
            if let onOpen { onOpen() } else { ConversationTalk.shared.continueTopic(map, t.id, web: web) }
        }
        .contextMenu { CMBoxMenu(text: t.label, map: map, topicID: t.id) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

struct CMLinks: Shape {
    let segments: [(CGPoint, CGPoint, Bool)]
    func path(in rect: CGRect) -> Path {
        var p = Path()
        for (a, b, _) in segments {
            p.move(to: a)
            let mx = (a.x + b.x) / 2
            p.addCurve(to: b, control1: CGPoint(x: mx, y: a.y), control2: CGPoint(x: mx, y: b.y))
        }
        return p
    }
}

struct CMHoverCard: View {
    let map: ConversationMap
    let topic: CMTopic
    @Binding var hovered: String?
    @EnvironmentObject var web: WebController
    var body: some View {
        let facts = map.facts(topic.id)
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 4) {
                Text(topic.label).font(.system(size: 12.5, weight: .semibold))
                if let tm = topic.time { Text("· " + tm).font(.system(size: 11).monospacedDigit()).foregroundStyle(Mono.faint) }
            }
            if !facts.isEmpty {
                Text("\(AssistantName.current) will pick up with").font(.system(size: 11)).foregroundStyle(Mono.muted)
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(facts, id: \.self) { f in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("•").foregroundStyle(Mono.muted)
                            Text(f).font(.system(size: 11.5)).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            HStack {
                Text("Opens Talk").font(.system(size: 11)).foregroundStyle(Mono.muted)
                Spacer()
                Button { ConversationTalk.shared.continueTopic(map, topic.id, web: web) } label: {
                    HStack(spacing: 4) { Text("Continue in Talk"); Image(systemName: "return") }
                        .font(.system(size: 11.5, weight: .medium)).foregroundStyle(Mono.bg)
                        .padding(.horizontal, 10).frame(height: 24)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Mono.text))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12).frame(width: 290, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Mono.bg))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Mono.line))
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
        .onHover { h in if h { hovered = topic.id } else if hovered == topic.id { hovered = nil } }
    }
}

/// Three cards along the bottom: the engine's suggestions after the talk, else the map's open topics.
struct CMSuggestedNext: View {
    let map: ConversationMap
    @EnvironmentObject var web: WebController

    struct Card: Identifiable { let id: String; let q: String; let why: String; let from: String; let topic: String? }

    var cards: [Card] {
        if let n = map.extra?.next, !n.isEmpty {
            return n.prefix(3).map { Card(id: $0.q, q: $0.q, why: $0.why, from: $0.from, topic: nil) }
        }
        var out = map.open.prefix(3).map { t in
            Card(id: t.id, q: t.label, why: t.openQuestions.first ?? "Suggested during the talk, not talked about yet.",
                 from: "Still open in the note", topic: t.id)
        }
        if out.count < 3, let u = map.unanswered {
            out.append(Card(id: "u", q: CMText.short(u.text, 70), why: "You asked at \(u.time); the map doesn't cover it yet.", from: "From the talk", topic: nil))
        }
        return out
    }

    var body: some View {
        let cs = cards
        if !cs.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                CMSectionHeading(title: "Suggested next", note: map.extra?.aim.isEmpty == false ? "from this talk and its aim: \(map.extra!.aim)" : "from this talk")
                HStack(alignment: .top, spacing: 12) {
                    ForEach(cs) { c in card(c) }
                }
            }
        }
    }

    private func card(_ c: Card) -> some View {
        Button {
            if let t = c.topic { ConversationTalk.shared.continueTopic(map, t, web: web) }
            else { ConversationTalk.shared.ask(c.q, map, web: web) }
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "sparkle").font(.system(size: 10))
                    Text(c.q).font(.system(size: 12.5, weight: .medium)).multilineTextAlignment(.leading)
                }
                .foregroundStyle(Mono.text)
                if !c.why.isEmpty { Text(c.why).font(.system(size: 11.5)).foregroundStyle(Mono.muted).multilineTextAlignment(.leading) }
                if !c.from.isEmpty { Text(c.from).font(.system(size: 10.5)).foregroundStyle(Mono.faint) }
            }
            .padding(12).frame(maxWidth: .infinity, minHeight: 86, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 10).fill(Mono.surface.opacity(0.5)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Mono.muted.opacity(0.7), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { CMBoxMenu(text: c.q, map: map, topicID: c.topic) }
        .help("Start Talk with this as your next question")
    }
}

// MARK: - Tiles

struct CMTilesView: View {
    let map: ConversationMap
    /// Test copies (-JunoMapOpenTiles YES): every tile starts open, for screenshots.
    @State private var open: Set<String> = UserDefaults.standard.bool(forKey: "JunoMapOpenTiles") ? ["*"] : []
    @ObservedObject private var index = ConversationIndex.shared

    var body: some View {
        let tiles = map.tileIDs.compactMap { map.topics[$0] }
        let open = self.open == ["*"] ? Set(tiles.filter(\.covered).map(\.id)) : self.open
        let rows = Self.rows(tiles, open: open)
        VStack(alignment: .leading, spacing: 12) {
            ForEach(rows.indices, id: \.self) { i in
                HStack(alignment: .top, spacing: 12) {
                    ForEach(rows[i]) { t in
                        CMTile(map: map, topic: t, open: open.contains(t.id), links: index.pastLinks(label: t.label, id: t.id, before: map.date, excluding: map.note)) {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) {
                                if NSEvent.modifierFlags.contains(.option) {
                                    self.open = open.contains(t.id) ? [] : Set(tiles.filter(\.covered).map(\.id))
                                } else if open.contains(t.id) { self.open = open.subtracting([t.id]) } else { self.open = open.union([t.id]) }
                            }
                        }
                    }
                    if rows[i].count == 1 && !open.contains(rows[i][0].id) { Color.clear.frame(maxWidth: .infinity, maxHeight: 1) }
                }
            }
        }
    }

    /// Two closed tiles side by side; an open tile takes the whole row.
    static func rows(_ tiles: [CMTopic], open: Set<String>) -> [[CMTopic]] {
        var out: [[CMTopic]] = [], cur: [CMTopic] = []
        for t in tiles {
            if open.contains(t.id) {
                if !cur.isEmpty { out.append(cur); cur = [] }
                out.append([t])
            } else {
                cur.append(t)
                if cur.count == 2 { out.append(cur); cur = [] }
            }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }
}

struct CMTile: View {
    let map: ConversationMap
    let topic: CMTopic
    let open: Bool
    let links: [CMNoteInfo]
    let toggle: () -> Void
    @EnvironmentObject var web: WebController
    @State private var hoverStep: String?

    var body: some View {
        let steps = open ? map.thread(topic.id) : []
        let members = map.tileMembers(topic.id).subtracting([topic.id]).compactMap { map.topics[$0] }.filter(\.covered)
        let turns = Set(steps.filter { $0.kind == .you }.map(\.id)).count
        let times = steps.compactMap(\.time)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: topic.covered ? "chevron.right" : "circle").font(.system(size: topic.covered ? 9 : 8, weight: .semibold))
                    .rotationEffect(.degrees(open ? 90 : 0)).foregroundStyle(Mono.muted).frame(width: 12)
                Text(topic.label).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(topic.covered ? Mono.text : Mono.muted)
                if !topic.key.isEmpty { CMFigure(text: topic.key) }
                Spacer(minLength: 6)
                Text(topic.covered ? meta(times: times, subs: members.count, turns: turns) : "still open")
                    .font(.system(size: 10.5).monospacedDigit()).foregroundStyle(Mono.faint).lineLimit(1)
            }
            if !open, let r = topic.reason ?? topic.openQuestions.first {
                Text(r).font(.system(size: 12)).foregroundStyle(Mono.muted).padding(.leading, 20).lineLimit(2)
            }
            if !links.isEmpty {
                VStack(alignment: .leading, spacing: 4) { ForEach(links, id: \.url) { CMPastLink(info: $0) } }.padding(.leading, 20)
            }
            if open {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(steps.enumerated()), id: \.element.id) { i, s in
                        step(s, last: i == steps.count - 1)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
                .padding(.leading, 6).padding(.top, 4)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 11).fill(Mono.bg))
        .overlay {
            if topic.covered {
                RoundedRectangle(cornerRadius: 11).strokeBorder(open ? Mono.text : Mono.line, lineWidth: open ? 1.4 : 1)
            } else {
                RoundedRectangle(cornerRadius: 11).strokeBorder(Mono.muted, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if topic.covered { toggle() } else { ConversationTalk.shared.continueTopic(map, topic.id, web: web) } }
        .contextMenu { CMBoxMenu(text: topic.label, map: map, topicID: topic.id) }
        .help(topic.covered ? (open ? "Click to fold (⌥-click folds all)" : "Click to open (⌥-click opens all)") : "Click to ask about this in Talk")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(topic.label + (open ? ", open" : ""))
    }

    private func meta(times: [String], subs: Int, turns: Int) -> String {
        var parts: [String] = []
        if let a = times.first ?? topic.time { parts.append(times.count > 1 && times.last != a ? "\(a) – \(times.last!)" : a) }
        if subs > 0 { parts.append("\(subs) subtopic\(subs == 1 ? "" : "s")") }
        if turns > 0 { parts.append("\(turns) turn\(turns == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }

    private func step(_ s: CMStep, last: Bool) -> some View {
        let filled = s.kind == .sub
        let on = hoverStep == s.id
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            ZStack {
                if filled { Circle().fill(Mono.text).frame(width: 9, height: 9) }
                else { Circle().strokeBorder(s.kind == .open ? Mono.faint : Mono.muted, style: StrokeStyle(lineWidth: 1.2, dash: s.kind == .open ? [2, 2] : [])).frame(width: 9, height: 9) }
            }
            .frame(width: 12)
            (Text(s.time.map { $0 + " " } ?? "").foregroundColor(Mono.faint).monospacedDigit()
             + Text(s.title).fontWeight(.semibold).foregroundColor(Mono.text)
             + Text((s.title.isEmpty || s.text.isEmpty ? "" : " · ") + (s.kind == .open ? "Open: " : "") + s.text).foregroundColor(s.kind == .open ? Mono.muted : Mono.text))
                .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
            if s.kind == .unanswered {
                Text("answer not saved").font(.system(size: 10)).foregroundStyle(Mono.faint)
                    .padding(.horizontal, 5).overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Mono.line))
            }
            Spacer(minLength: 4)
            if on {
                HStack(spacing: 4) { Text("Continue from here"); Image(systemName: "return") }
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(Mono.bg)
                    .padding(.horizontal, 8).frame(height: 22)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Mono.text))
            }
        }
        .padding(.vertical, 6).padding(.horizontal, 6)
        .background(RoundedRectangle(cornerRadius: 7).fill(on ? Mono.hover : .clear))
        .overlay(alignment: .leading) {
            if !last { Rectangle().fill(Mono.line).frame(width: 1).offset(x: 11.5, y: 14) }
        }
        .contentShape(Rectangle())
        .onHover { h in hoverStep = h ? s.id : (hoverStep == s.id ? nil : hoverStep) }
        .onTapGesture {
            if let id = s.topicID ?? Optional(topic.id), s.kind == .sub || s.kind == .open { ConversationTalk.shared.continueTopic(map, id, web: web) }
            else { ConversationTalk.shared.ask("Let's pick up from \(s.time ?? "there") in our talk: \(CMText.short(s.text, 140))", map, web: web, about: topic.label) }
        }
        .contextMenu { CMBoxMenu(text: s.title.isEmpty ? CMText.short(s.text, 60) : s.title, map: map, topicID: s.topicID) }
    }
}

// MARK: - Why / How ladder

struct CMWhyHowView: View {
    let map: ConversationMap
    @State private var centre: String?
    @EnvironmentObject var web: WebController

    /// The ladder for a topic: the engine's after the talk; until then one built from the map (reasons go up, the
    /// topic's parts and open questions go down, and a dashed question at the top asks for the purpose).
    func ladder(_ t: CMTopic) -> (CMExtra.Ladder, fromEngine: Bool) {
        if let l = map.extra?.ladders.first(where: { $0.topic.caseInsensitiveCompare(t.label) == .orderedSame }) { return (l, true) }
        var why: [CMExtra.Rung] = t.details.filter { $0.kind == "r" }.prefix(2).map { CMExtra.Rung(text: $0.text, src: "said " + (t.time ?? "")) }
        if let p = t.parent, let pt = map.topics[p] { why.append(CMExtra.Rung(text: "Part of \(pt.label.lowercased())", src: "inferred")) }
        why.append(CMExtra.Rung(text: "Why does \(t.label.lowercased()) matter to you?", src: "ask"))
        var how: [CMExtra.How] = t.children.compactMap { map.topics[$0] }.prefix(3).map { c in
            CMExtra.How(text: c.label, src: c.covered ? "said " + (c.time ?? "") : "ask",
                        kids: c.details.filter { $0.kind != "?" }.prefix(2).map(\.text) + c.openQuestions.prefix(1))
        }
        if how.count < 3, let q = t.openQuestions.first { how.append(CMExtra.How(text: q, src: "ask", kids: [])) }
        return (CMExtra.Ladder(topic: t.label, why: why, how: how), false)
    }

    var candidates: [CMTopic] {
        let fromEngine = (map.extra?.ladders ?? []).compactMap { l in map.covered.first { $0.label.caseInsensitiveCompare(l.topic) == .orderedSame } }
        let rest = map.tileIDs.compactMap { map.topics[$0] }.filter { t in t.covered && !fromEngine.contains { $0.id == t.id } }
        return fromEngine + rest
    }

    var body: some View {
        let cands = candidates
        if let t = cands.first(where: { $0.id == centre }) ?? cands.first(where: { $0.depth == 1 }) ?? cands.first {
            let (lad, engine) = ladder(t)
            HStack(alignment: .top, spacing: 22) {
                VStack(spacing: 0) {
                    if cands.count > 1 {
                        Picker("From", selection: Binding(get: { t.id }, set: { centre = $0 })) {
                            ForEach(cands) { Text($0.label).tag($0.id) }
                        }
                        .pickerStyle(.menu).fixedSize().padding(.bottom, 10)
                    }
                    Text("▲  WHY? · PURPOSE").font(.system(size: 10.5, weight: .semibold)).kerning(1).foregroundStyle(Mono.muted).padding(.bottom, 8)
                    ForEach(Array(lad.why.enumerated().reversed()), id: \.offset) { i, r in
                        rung(label: "WHY \(i + 1)", text: r.text, src: r.src, ask: r.ask)
                        connector
                    }
                    rung(label: "TOPIC", text: t.label, src: [t.time, t.details.isEmpty ? nil : "\(t.details.count) fact\(t.details.count == 1 ? "" : "s")"].compactMap { $0 }.joined(separator: " · "),
                         ask: false, topic: true, topicID: t.id)
                    Text("▼  HOW? · MEANS AND NEXT STEPS").font(.system(size: 10.5, weight: .semibold)).kerning(1).foregroundStyle(Mono.muted)
                        .padding(.top, 14).padding(.bottom, 8)
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(Array(lad.how.prefix(3).enumerated()), id: \.offset) { _, h in howCard(h) }
                    }
                    if !engine {
                        Text("\(AssistantName.current) fills in the full why and how after a talk, in a quiet moment. This one is drawn from the map.")
                            .font(.system(size: 11)).foregroundStyle(Mono.faint).padding(.top, 10)
                    }
                }
                .frame(maxWidth: .infinity)
                legend(lad)
                    .frame(width: 250)
            }
            .id(t.id)
        } else {
            Text("The why and how fill in once a topic has been talked about.").font(.system(size: 12)).foregroundStyle(Mono.muted)
        }
    }

    private var connector: some View { Rectangle().fill(Mono.line).frame(width: 1, height: 14) }

    private func srcLabel(_ s: String) -> String { s == "ask" ? "ask next ✦" : s.replacingOccurrences(of: "said ", with: "") }

    private func rung(label: String, text: String, src: String, ask: Bool, topic: Bool = false, topicID: String? = nil) -> some View {
        HStack(spacing: 14) {
            Text(label).font(.system(size: 10, weight: .semibold)).kerning(1).foregroundStyle(Mono.muted).frame(width: 48, alignment: .leading)
            Text(text).font(.system(size: topic ? 13.5 : 12.5, weight: topic ? .semibold : .regular)).foregroundStyle(ask ? Mono.muted : Mono.text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Text(srcLabel(src)).font(.system(size: 10.5).monospacedDigit()).foregroundStyle(Mono.faint).lineLimit(1)
        }
        .padding(.horizontal, 16).padding(.vertical, topic ? 13 : 10)
        .frame(maxWidth: 560)
        .background(RoundedRectangle(cornerRadius: 9).fill(topic ? Mono.bg : Mono.surface))
        .overlay {
            if ask { RoundedRectangle(cornerRadius: 9).strokeBorder(Mono.muted, style: StrokeStyle(lineWidth: 1, dash: [4, 3])) }
            else { RoundedRectangle(cornerRadius: 9).strokeBorder(topic ? Mono.text : Mono.line, lineWidth: topic ? 1.6 : 1) }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if let topicID { ConversationTalk.shared.continueTopic(map, topicID, web: web) }
            else if ask { ConversationTalk.shared.ask(text, map, web: web) }
            else { ConversationTalk.shared.askWhy(text, map, web: web) }
        }
        .contextMenu { CMBoxMenu(text: text, map: map, topicID: topicID) }
        .help(ask ? "A question \(AssistantName.current) suggests: click to ask it in Talk" : "Click to ask why, one step up · right-click for more")
    }

    private func howCard(_ h: CMExtra.How) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                if h.ask { Image(systemName: "sparkle").font(.system(size: 9.5)) }
                Text(h.text).font(.system(size: 12.5, weight: .medium)).fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(h.ask ? Mono.muted : Mono.text)
            Text(srcLabel(h.src)).font(.system(size: 10.5)).foregroundStyle(Mono.faint)
            ForEach(Array(h.kids.prefix(2).enumerated()), id: \.offset) { _, k in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("•").foregroundStyle(Mono.muted)
                    Text(k).font(.system(size: 11.5)).foregroundStyle(Mono.text).fixedSize(horizontal: false, vertical: true)
                }
            }
            if h.kids.count > 2 { Text("+\(h.kids.count - 2) more").font(.system(size: 11)).foregroundStyle(Mono.muted).help(h.kids.dropFirst(2).joined(separator: "\n")) }
        }
        .padding(12).frame(maxWidth: .infinity, minHeight: 90, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 9).fill(Mono.surface))
        .overlay {
            if h.ask { RoundedRectangle(cornerRadius: 9).strokeBorder(Mono.muted, style: StrokeStyle(lineWidth: 1, dash: [4, 3])) }
            else { RoundedRectangle(cornerRadius: 9).strokeBorder(Mono.line) }
        }
        .contentShape(Rectangle())
        .onTapGesture { h.ask ? ConversationTalk.shared.ask(h.text, map, web: web) : ConversationTalk.shared.askHow(h.text, map, web: web) }
        .contextMenu { CMBoxMenu(text: h.text, map: map) }
        .help(h.ask ? "Click to ask it in Talk" : "Click to ask how, one step down · right-click for more")
    }

    private func legend(_ lad: CMExtra.Ladder) -> some View {
        let asks = lad.why.filter(\.ask).map(\.text) + lad.how.filter(\.ask).map(\.text) + lad.how.flatMap(\.kids).filter { $0.hasSuffix("?") }
        return VStack(alignment: .leading, spacing: 10) {
            CMSectionHeading(title: "How to read it")
            legendRow(RoundedRectangle(cornerRadius: 4).strokeBorder(Mono.text, lineWidth: 1.6), "The topic you started from")
            legendRow(RoundedRectangle(cornerRadius: 4).fill(Mono.surface).overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Mono.line)), "From the talk or memory, with its source")
            legendRow(RoundedRectangle(cornerRadius: 4).strokeBorder(Mono.muted, style: StrokeStyle(lineWidth: 1, dash: [3, 2])), "A question \(AssistantName.current) suggests asking next")
            if !asks.isEmpty {
                CMSectionHeading(title: "Ask next").padding(.top, 10)
                ForEach(Array(asks.prefix(3).enumerated()), id: \.offset) { _, q in
                    Button { ConversationTalk.shared.ask(q, map, web: web) } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: "sparkle").font(.system(size: 10))
                            Text(q).font(.system(size: 12, weight: .medium)).multilineTextAlignment(.leading)
                        }
                        .foregroundStyle(Mono.text)
                        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Mono.muted, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            (Text("Right-click any box: ") + Text("Ask why").foregroundColor(Mono.text) + Text(", ") + Text("Ask how").foregroundColor(Mono.text) + Text(", or Continue in Talk."))
                .font(.system(size: 11.5)).foregroundStyle(Mono.muted).padding(.top, 6)
        }
    }

    private func legendRow<S: View>(_ swatch: S, _ text: String) -> some View {
        HStack(spacing: 10) {
            swatch.frame(width: 22, height: 14)
            Text(text).font(.system(size: 11.5)).foregroundStyle(Mono.muted).fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Table

struct CMTableView: View {
    let map: ConversationMap
    var compact = false
    @State private var tab = 0
    @ObservedObject private var index = ConversationIndex.shared
    @ObservedObject private var history = HistoryStore.shared

    /// This talk's comparisons, then those from other talks on the same subject (newest first).
    var tables: [CMComparison] {
        var out = map.comparisons()
        if compact { return out }
        let mine = Set(SubjectIndex.shared.subjects(for: map.note))
        guard !mine.isEmpty else { return out }
        let others = index.infos.values
            .filter { $0.url != map.note && $0.comparisons > 0 && !mine.isDisjoint(with: SubjectIndex.shared.subjects(for: $0.url)) }
            .sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
            .prefix(3)
        for o in others { out += ConversationMap.load(o.url).comparisons() }
        return out
    }

    var body: some View {
        let ts = tables
        if ts.isEmpty {
            topicTable
        } else {
            let i = min(tab, ts.count - 1)
            VStack(alignment: .leading, spacing: 0) {
                if ts.count > 1 {
                    HStack(spacing: 2) {
                        ForEach(Array(ts.enumerated()), id: \.offset) { j, t in
                            Button { withAnimation(.easeOut(duration: 0.18)) { tab = j } } label: {
                                HStack(spacing: 8) {
                                    Text(t.title).font(.system(size: 12, weight: j == i ? .medium : .regular)).lineLimit(1)
                                    Text("\(t.options.count)").font(.system(size: 10.5).monospacedDigit()).foregroundStyle(Mono.faint)
                                }
                                .foregroundStyle(j == i ? Mono.text : Mono.muted)
                                .padding(.horizontal, 14).frame(height: 32)
                                .background(UnevenRoundedRectangle(topLeadingRadius: 8, topTrailingRadius: 8).fill(j == i ? Mono.bg : .clear))
                                .overlay(UnevenRoundedRectangle(topLeadingRadius: 8, topTrailingRadius: 8).strokeBorder(j == i ? Mono.line : .clear))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(t.note == map.note ? "From this talk" : "From the talk on \(CMText.dayTime(t.noteDate))")
                        }
                    }
                }
                comparison(ts[i])
                    .id(ts[i].id)
                    .transition(.opacity)
                if !compact { fromLine(ts) .padding(.top, 10) }
            }
        }
    }

    private func numeric(_ s: String?) -> Double? {
        guard let s else { return nil }
        let digits = s.replacingOccurrences(of: ",", with: "")
        guard let r = digits.range(of: #"\d+(\.\d+)?"#, options: .regularExpression) else { return nil }
        return Double(digits[r])
    }

    private func comparison(_ c: CMComparison) -> some View {
        let firstKey = c.keys.first
        let nums = c.options.map { o in numeric(firstKey.flatMap { c.value(o, $0) }) }
        let maxV = nums.compactMap { $0 }.max()
        let standout = (nums.compactMap { $0 }.count >= 2) ? nums.firstIndex { $0 == maxV } : nil
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                cell("Option", head: true).frame(width: compact ? 120 : 170, alignment: .leading)
                ForEach(c.keys.prefix(compact ? 1 : 6), id: \.self) { k in cell(k, head: true) }
                if !compact { cell("Said in", head: true).frame(width: 190, alignment: .leading) }
            }
            .background(Mono.surface)
            ForEach(Array(c.options.enumerated()), id: \.offset) { oi, o in
                Divider().overlay(Mono.line)
                HStack(alignment: .top, spacing: 0) {
                    HStack(spacing: 6) {
                        Text(o).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Mono.text)
                        if oi == standout && !compact { Text("highest").font(.system(size: 10)).padding(.horizontal, 5).frame(height: 16)
                            .background(RoundedRectangle(cornerRadius: 4).fill(Mono.raised)) }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 10).frame(width: compact ? 120 : 170, alignment: .leading)
                    ForEach(c.keys.prefix(compact ? 1 : 6), id: \.self) { k in
                        HStack(spacing: 5) {
                            Text(c.value(o, k) ?? "not given").font(.system(size: 12.5).monospacedDigit())
                                .foregroundStyle(c.value(o, k) == nil ? Mono.faint : Mono.text).fixedSize(horizontal: false, vertical: true)
                            if c.unverified && c.value(o, k) != nil && !compact {
                                Text("unverified").font(.system(size: 10)).foregroundStyle(Mono.faint).padding(.horizontal, 4)
                                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Mono.faint, style: StrokeStyle(lineWidth: 1, dash: [2, 2])))
                                    .help("\(AssistantName.current) said it couldn't check this online")
                            }
                        }
                        .padding(.horizontal, 12).padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if !compact {
                        saidIn(c).padding(.horizontal, 12).padding(.vertical, 8).frame(width: 190, alignment: .leading)
                    }
                }
                .overlay(alignment: .leading) { if oi == standout && !compact { Rectangle().fill(Mono.text).frame(width: 3) } }
            }
        }
        .background(RoundedRectangle(cornerRadius: 9).fill(Mono.bg))
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Mono.line))
    }

    private func cell(_ s: String, head: Bool) -> some View {
        Text(s).font(.system(size: head ? 11.5 : 12.5, weight: head ? .medium : .regular)).foregroundStyle(head ? Mono.muted : Mono.text)
            .lineLimit(1).padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
    }

    private func saidIn(_ c: CMComparison) -> some View {
        Button { if c.note != map.note { history.focus = c.note } } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.up.right").font(.system(size: 8.5, weight: .semibold))
                Text(CMText.day(c.noteDate) + (c.time.map { " · " + $0 } ?? "")).monospacedDigit()
                if c.note != map.note { Text("· other talk").foregroundStyle(Mono.faint) }
            }
            .font(.system(size: 10.5)).foregroundStyle(Mono.muted)
            .padding(.horizontal, 7).frame(height: 20)
            .background(RoundedRectangle(cornerRadius: 5).fill(Mono.raised))
        }
        .buttonStyle(.plain)
        .help(c.note == map.note ? "Said in this talk at \(c.time ?? "")" : "Open the talk on \(CMText.dayTime(c.noteDate)) in History")
    }

    private func fromLine(_ ts: [CMComparison]) -> some View {
        let notes = Array(NSOrderedSet(array: ts.map(\.note))) as? [URL] ?? []
        return HStack(spacing: 8) {
            Text("From").font(.system(size: 11.5)).foregroundStyle(Mono.muted)
            ForEach(notes, id: \.self) { u in
                if let info = index.infos[u] { CMPastLink(info: info) }
            }
        }
    }

    /// No comparison in this talk: the topics themselves, with their figures and when they came up.
    private var topicTable: some View {
        let rows = map.timedTopics
        return VStack(alignment: .leading, spacing: 8) {
            if !compact {
                Text("No options were weighed side by side in this talk, so the table lists its topics.")
                    .font(.system(size: 11.5)).foregroundStyle(Mono.faint)
            }
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    cell("Topic", head: true).frame(width: 220, alignment: .leading)
                    cell("Figure", head: true).frame(width: 130, alignment: .leading)
                    if !compact { cell("Said at", head: true).frame(width: 80, alignment: .leading); cell("What was said", head: true) }
                }
                .background(Mono.surface)
                ForEach(rows) { t in
                    Divider().overlay(Mono.line)
                    HStack(alignment: .top, spacing: 0) {
                        Text(t.label).font(.system(size: 12.5, weight: t.depth == 0 ? .medium : .regular)).padding(.leading, CGFloat(min(t.depth, 3)) * 10)
                            .padding(.horizontal, 12).padding(.vertical, 9).frame(width: 220, alignment: .leading)
                        Text(t.key.isEmpty ? "–" : t.key).font(.system(size: 12.5).monospacedDigit()).foregroundStyle(t.key.isEmpty ? Mono.faint : Mono.text)
                            .padding(.horizontal, 12).padding(.vertical, 9).frame(width: 130, alignment: .leading)
                        if !compact {
                            Text(t.time ?? "").font(.system(size: 12).monospacedDigit()).foregroundStyle(Mono.muted)
                                .padding(.horizontal, 12).padding(.vertical, 9).frame(width: 80, alignment: .leading)
                            Text(t.details.filter { $0.kind != "#" || t.key.isEmpty }.map(\.text).first ?? t.details.first?.text ?? "")
                                .font(.system(size: 12)).foregroundStyle(Mono.muted).padding(.horizontal, 12).padding(.vertical, 9)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .foregroundStyle(Mono.text)
                }
            }
            .background(RoundedRectangle(cornerRadius: 9).fill(Mono.bg))
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Mono.line))
        }
    }
}

// MARK: - Timeline

struct CMTimelineView: View {
    let map: ConversationMap
    var compact = false
    @EnvironmentObject var web: WebController
    @State private var drawn = false

    var body: some View {
        let mains = map.timedTopics.filter { $0.depth <= 1 }
        HStack(alignment: .top, spacing: 24) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(mains.enumerated()), id: \.element.id) { i, t in
                    entry(t).opacity(drawn ? 1 : 0)
                        .animation(.easeOut(duration: 0.2).delay(Double(i) * 0.08), value: drawn)
                }
                if !map.open.isEmpty && !compact {
                    HStack(alignment: .top, spacing: 12) {
                        Text("next").font(.system(size: 10.5)).foregroundStyle(Mono.faint).frame(width: 40, alignment: .trailing)
                        Circle().strokeBorder(Mono.muted, style: StrokeStyle(lineWidth: 1, dash: [2, 2])).frame(width: 10, height: 10).padding(.top, 3)
                        FlowRow(spacing: 6) {
                            ForEach(map.open) { t in
                                Button { ConversationTalk.shared.continueTopic(map, t.id, web: web) } label: {
                                    Text(t.label).font(.system(size: 11.5)).foregroundStyle(Mono.muted).padding(.horizontal, 9).frame(height: 22)
                                        .overlay(Capsule().strokeBorder(Mono.muted, style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.top, 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !compact { figures.frame(width: 230) }
        }
        .onAppear { drawn = true }
    }

    private func entry(_ t: CMTopic) -> some View {
        let subs = map.tileMembers(t.id).subtracting([t.id]).compactMap { map.topics[$0] }.filter(\.covered)
        let said = map.userLine(turn: t.turn).map { map.lines[$0].text }
        return HStack(alignment: .top, spacing: 12) {
            Text(t.time ?? "").font(.system(size: 10.5).monospacedDigit()).foregroundStyle(Mono.faint).frame(width: 40, alignment: .trailing).padding(.top, 2)
            VStack(spacing: 0) {
                Circle().fill(t.depth == 0 ? Mono.text : Mono.muted).frame(width: 10, height: 10).padding(.top, 3)
                Rectangle().fill(Mono.line).frame(width: 1).frame(maxHeight: .infinity)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(t.label).font(.system(size: compact ? 12 : 13, weight: .semibold)).foregroundStyle(Mono.text)
                if let said, !compact { Text("“\(CMText.short(said, 110))”").font(.system(size: 11.5)).italic().foregroundStyle(Mono.muted) }
                if !subs.isEmpty {
                    FlowRow(spacing: 6) {
                        ForEach(subs) { s in
                            Text(s.label + (s.key.isEmpty ? "" : " · " + s.key)).font(.system(size: 11)).foregroundStyle(Mono.text)
                                .padding(.horizontal, 8).frame(height: 20)
                                .background(Capsule().fill(Mono.raised))
                                .onTapGesture { ConversationTalk.shared.continueTopic(map, s.id, web: web) }
                                .contextMenu { CMBoxMenu(text: s.label, map: map, topicID: s.id) }
                        }
                    }
                }
            }
            .padding(.bottom, compact ? 8 : 16)
            .contentShape(Rectangle())
            .onTapGesture { ConversationTalk.shared.continueTopic(map, t.id, web: web) }
            .contextMenu { CMBoxMenu(text: t.label, map: map, topicID: t.id) }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var figures: some View {
        let nums = map.covered.flatMap { t in t.details.filter { $0.kind == "#" }.map { (t.label, $0.text) } }
        return VStack(alignment: .leading, spacing: 8) {
            CMSectionHeading(title: "Key figures")
            if nums.isEmpty { Text("No figures were said.").font(.system(size: 11.5)).foregroundStyle(Mono.faint) }
            ForEach(Array(nums.prefix(6).enumerated()), id: \.offset) { _, n in
                VStack(alignment: .leading, spacing: 2) {
                    CMFigure(text: CMText.keyFigure(n.1))
                    Text(n.0).font(.system(size: 11)).foregroundStyle(Mono.muted)
                }
            }
        }
    }
}
