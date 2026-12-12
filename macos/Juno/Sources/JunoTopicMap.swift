import AppKit
import SwiftUI
import WebKit

// v0.12 Topic map (owner's pick B, 11 Dec 2026): the talk as a live Mermaid map with a topic list under it.
// The engine sends the whole map after each spoken reply (event t=topicmap): a Mermaid source per style and
// the outline. Picking a style here only switches which source is drawn (no model time) and tells the engine,
// so the session note saves the same style. A dotted (suggested) topic, clicked in the map or the list, is
// sent as your next turn.

// v0.13 (owner's pick A, 12 Dec 2026): each topic carries its details (numbers taken from the reply by rule, and
// the talker's reasons, open questions and decisions), listed under it here; the map box shows one key figure.
struct TopicDetail: Equatable, Hashable {
    let kind: String   // "#" number or fact, "r" reason, "?" open question, "d" decided
    let text: String
    let turn: Int

    var glyph: String { ["#": "#", "r": "→", "?": "?", "d": "✓"][kind] ?? "·" }
    var what: String { ["#": "Number", "r": "Reason", "?": "Open question", "d": "Decided"][kind] ?? "Detail" }
}

struct TopicRow: Identifiable, Equatable {
    let id: String
    let label: String
    let depth: Int
    let status: String   // cov, cur (talked about in the last turn) or sug (worth exploring next)
    let turn: Int
    var key: String = ""
    var details: [TopicDetail] = []   // newest first, open questions before the rest
}

@MainActor
final class TopicMapStore: ObservableObject {
    static let shared = TopicMapStore()

    // v0.13.1 (owner, 12 Dec 2026): Auto plus four plainly named styles. Trail is folded into Flow (the same
    // order of topics, plus question diamonds); the engine reads an old "trail" as Flow.
    struct Style: Identifiable { let id: String; let name: String; let symbol: String }
    static let styles: [Style] = [
        Style(id: "explore", name: "Mind map", symbol: "circle.hexagongrid"),
        Style(id: "decide", name: "Flow", symbol: "arrow.triangle.branch"),
        Style(id: "plan", name: "Timeline", symbol: "calendar.day.timeline.left"),
        Style(id: "compare", name: "Table", symbol: "tablecells"),
    ]
    static func name(_ id: String) -> String { styles.first { $0.id == (id == "trail" ? "decide" : id) }?.name ?? "Mind map" }
    static let emptyText: [String: String] = [
        "plan": "Timeline fills in when the talk has times or phases, like weeks or \"before you go\".",
        "compare": "Table fills in once two options are weighed, like Tokyo or Kyoto.",
    ]

    @Published private(set) var turn = 0
    @Published private(set) var auto = "explore"
    @Published private(set) var pinned: String?
    @Published private(set) var reason = ""
    @Published private(set) var maps: [String: String] = [:]
    @Published private(set) var rows: [TopicRow] = []
    @Published private(set) var lastMs = 0
    @Published private(set) var subjects = 1   // separate maps: one per unrelated subject

    var style: String { let s = pinned ?? auto; return s == "trail" ? "decide" : s }
    var isEmpty: Bool { rows.isEmpty }
    var covered: Int { rows.filter { $0.status != "sug" }.count }
    var open: Int { rows.filter { $0.status == "sug" }.count }
    var detailCount: Int { rows.reduce(0) { $0 + $1.details.count } }

    func apply(_ e: [String: Any]) {
        if (e["reset"] as? Bool) == true {
            turn = 0; auto = "explore"; pinned = nil; reason = ""; maps = [:]; rows = []; subjects = 1
            return
        }
        turn = e["turn"] as? Int ?? turn
        auto = e["auto"] as? String ?? auto
        pinned = e["pinned"] as? String
        reason = e["reason"] as? String ?? ""
        lastMs = e["ms"] as? Int ?? 0
        subjects = e["subjects"] as? Int ?? 1
        maps = ((e["maps"] as? [String: Any]) ?? [:]).compactMapValues { $0 as? String }
        rows = ((e["outline"] as? [[String: Any]]) ?? []).map { d in
            TopicRow(id: d["id"] as? String ?? UUID().uuidString, label: d["label"] as? String ?? "",
                     depth: d["depth"] as? Int ?? 0, status: d["status"] as? String ?? "sug", turn: d["turn"] as? Int ?? 0,
                     key: d["key"] as? String ?? "",
                     details: ((d["details"] as? [[String: Any]]) ?? []).compactMap { x in
                         guard let t = x["t"] as? String, !t.isEmpty else { return nil }
                         return TopicDetail(kind: x["k"] as? String ?? "#", text: t, turn: x["turn"] as? Int ?? 0)
                     })
        }
    }

    /// nil = Auto. Applied here at once; the engine pins it for the talk and the note.
    func pick(_ id: String?, web: WebController) {
        pinned = id
        if let id { reason = "\(Self.name(id)) for this talk" }
        web.sendToEngine(["type": "topic_style", "style": id ?? "auto"])
    }

    /// A suggested topic becomes your next turn.
    func goInto(_ label: String, web: WebController) {
        let t = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        web.sayOrStart("Tell me about \(t.prefix(1).lowercased() + t.dropFirst()).")
    }

    /// The engine only updates the map while this panel is on screen and open (it costs GPU time after replies).
    /// Set by the panel itself, so a hidden right column or a folded panel counts as off.
    nonisolated static var panelShowing: Bool { UserDefaults.standard.bool(forKey: "junoTopicMapOnScreen") }
    nonisolated static func setOnScreen(_ on: Bool) { UserDefaults.standard.set(on, forKey: "junoTopicMapOnScreen") }

    /// Screenshots and UI checks (-JunoDemo topics): a map the engine wrote, from -JunoDemoTopics <file.json>.
    @discardableResult
    func loadDemo() -> [(String, String)]? {
        guard let p = UserDefaults.standard.string(forKey: "JunoDemoTopics"),
              let d = try? Data(contentsOf: URL(fileURLWithPath: p)),
              let e = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        apply(e)
        if let s = UserDefaults.standard.string(forKey: "JunoDemoTopicStyle"), Self.styles.contains(where: { $0.id == s }) {
            pinned = s; reason = "\(Self.name(s)) for this talk"
        }
        let pairs = ((e["turns"] as? [[String]]) ?? []).compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil }
        return pairs.isEmpty ? nil : pairs
    }
}

// MARK: - The panel

struct TopicMapPanel: View {
    @EnvironmentObject var web: WebController
    @ObservedObject private var store = TopicMapStore.shared
    @AppStorage("junoTopicListHeight") private var listHeight: Double = 150
    let height: Double
    /// v0.14: in the bottom area (wide and short) the topic list sits to the right of the map, not under it.
    var sideBySide = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(store.isEmpty ? "No topics yet" : "\(store.covered) talked · \(store.open) open"
                     + (store.subjects > 1 ? " · \(store.subjects) maps" : "")
                     + (store.detailCount > 0 ? " · \(store.detailCount) details" : ""))
                    .font(.system(size: 10.5).monospacedDigit()).foregroundStyle(Mono.muted).lineLimit(1)
                    .help("\(store.covered) topics talked about, \(store.open) worth exploring next, "
                          + (store.subjects > 1 ? "\(store.subjects) separate maps for unrelated subjects, " : "")
                          + "\(store.detailCount) details: numbers, reasons, open questions and decisions")
                Spacer(minLength: 4)
                styleMenu
            }
            .padding(.bottom, 3)
            if sideBySide {
                GeometryReader { g in
                    HStack(spacing: 8) {
                        map
                        outline.frame(width: min(260, g.size.width * 0.42))
                    }
                }
            } else {
                map
                PaneDivider(direction: .rows, sign: -1, current: { listHeight },
                            update: { listHeight = min(max($0, 44), max(60, height - 120)) },
                            onDoubleClick: { listHeight = 150 })
                    .padding(.vertical, 3)
                outline.frame(height: min(listHeight, max(44, height - 120)))
            }
        }
        .frame(height: height)
        .onAppear { TopicMapStore.setOnScreen(true); syncEngine() }
        .onDisappear { TopicMapStore.setOnScreen(false); web.sendToEngine(["type": "topics", "on": false]) }
        .onChange(of: web.live) { _, _ in syncEngine() }
    }

    private var map: some View {
        TopicMapWebView(source: store.maps[store.style],
                        empty: store.isEmpty ? nil : TopicMapStore.emptyText[store.style]) { label in
            store.goInto(label, web: web)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 7).fill(Mono.surface))
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Conversation map diagram")
    }

    private func syncEngine() { web.sendToEngine(["type": "topics", "on": TopicMapStore.panelShowing]) }

    /// Auto (the default) and the four styles. A style that can't draw this talk yet is greyed out.
    private var styleMenu: some View {
        Menu {
            Button { store.pick(nil, web: web) } label: {
                Label("Auto", systemImage: store.pinned == nil ? "checkmark" : "sparkles")
            }
            Divider()
            ForEach(TopicMapStore.styles) { s in
                Button { store.pick(s.id, web: web) } label: {
                    Label(s.name, systemImage: store.pinned == s.id ? "checkmark" : s.symbol)
                }
                .disabled(!store.isEmpty && store.maps[s.id] == nil)
            }
        } label: {
            HStack(spacing: 4) {
                Text(store.pinned == nil ? "Auto" : TopicMapStore.name(store.style)).font(.system(size: 11))
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(Mono.text)
            .padding(.horizontal, 7).frame(height: 21)
            .background(RoundedRectangle(cornerRadius: 6).strokeBorder(Mono.line))
            .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help(store.pinned == nil ? "Auto: showing \(TopicMapStore.name(store.style)), picked from the talk"
                                  : "\(TopicMapStore.name(store.style)) for this talk")
        .accessibilityLabel(store.pinned == nil ? "Map style: Auto, showing \(TopicMapStore.name(store.style))"
                                                : "Map style: \(TopicMapStore.name(store.style))")
    }

    private var outline: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(store.rows) { r in
                    TopicOutlineRow(row: r) { store.goInto(r.label, web: web) }
                    if !r.details.isEmpty { TopicDetailList(row: r) }
                }
                if store.isEmpty {
                    Text("Topics you talk about are listed here, with the ones worth exploring next.")
                        .font(.system(size: 11)).foregroundStyle(Mono.faint).padding(.vertical, 6)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// The details under a topic: the current topic shows all of them; others show their open questions (always,
/// however old) and the newest two, with a "+N more" line that opens the rest.
struct TopicDetailList: View {
    let row: TopicRow
    @State private var expanded = false

    var body: some View {
        let all = row.status == "cur" || expanded
        let open = row.details.filter { $0.kind == "?" }
        let shown = all ? row.details : Array(row.details.prefix(max(2, open.count)))
        let hidden = row.details.count - shown.count
        VStack(alignment: .leading, spacing: 1) {
            ForEach(shown, id: \.self) { d in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(d.glyph).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Mono.faint)
                        .frame(width: 10)
                    Text(d.text).font(.system(size: 11))
                        .foregroundStyle(d.kind == "?" || d.kind == "d" ? Mono.text : Mono.muted)
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .help("\(d.what), turn \(d.turn): \(d.text)")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(d.what): \(d.text)")
            }
            if hidden > 0 || (expanded && row.status != "cur") {
                Button { expanded.toggle() } label: {
                    Text(expanded ? "Show less" : "+\(hidden) more").font(.system(size: 10)).foregroundStyle(Mono.faint)
                }
                .buttonStyle(.plain).padding(.leading, 16)
                .accessibilityLabel(expanded ? "Show fewer details for \(row.label)" : "Show \(hidden) more details for \(row.label)")
            }
        }
        .padding(.leading, 4 + 11 + 7 + CGFloat(min(row.depth, 6)) * 12).padding(.trailing, 4).padding(.bottom, 4)
    }
}

struct TopicOutlineRow: View {
    let row: TopicRow
    let go: () -> Void
    @State private var hover = false

    var body: some View {
        let open = row.status == "sug"
        HStack(spacing: 7) {
            ZStack {
                if open {
                    Circle().strokeBorder(Mono.muted, style: StrokeStyle(lineWidth: 1, dash: [1.5, 1.5]))
                } else {
                    Circle().fill(Mono.text)
                    if row.status == "cur" { Circle().strokeBorder(Mono.text, lineWidth: 1).padding(-2.5) }
                }
            }
            .frame(width: 6, height: 6).frame(width: 11)
            Text(row.label).font(.system(size: 11.5, weight: row.status == "cur" ? .semibold : .regular))
                .foregroundStyle(open && !hover ? Mono.muted : Mono.text).lineLimit(1)
            Spacer(minLength: 4)
            if open {
                Text("Go into").font(.system(size: 10)).foregroundStyle(Mono.faint).opacity(hover ? 1 : 0)
            } else {
                Text("turn \(row.turn)").font(.system(size: 10).monospacedDigit()).foregroundStyle(Mono.faint)
            }
        }
        .padding(.leading, 4 + CGFloat(min(row.depth, 6)) * 12).padding(.trailing, 4).frame(height: 21)
        .background(RoundedRectangle(cornerRadius: 5).fill(open && hover ? Mono.hover : .clear))
        .contentShape(Rectangle())
        .onHover { hover = open && $0 }
        .onTapGesture { if open { go() } }
        .help(open ? "Ask Juno about this next" : "Talked about in turn \(row.turn)")
        .accessibilityElement(children: .combine)
        .accessibilityLabel(open ? "\(row.label), to explore" : "\(row.label), talked about")
        .accessibilityAddTraits(open ? .isButton : [])
        .accessibilityAction { if open { go() } }
    }
}

// MARK: - The diagram (one web view for the panel's life; new maps are drawn in place)

struct TopicMapWebView: NSViewRepresentable {
    let source: String?
    let empty: String?
    let pick: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(pick: pick) }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.userContentController.add(context.coordinator, name: "topics")
        let v = WKWebView(frame: .zero, configuration: cfg)
        v.setValue(false, forKey: "drawsBackground")
        v.allowsMagnification = true   // pinch to zoom a big map
        JunoPalette.attachTopicMap(v)   // v0.16: the theme's colours and type
        v.keepPaintingInBackgroundTest()
        v.navigationDelegate = context.coordinator
        context.coordinator.view = v
        if let page = Bundle.main.url(forResource: "topicmap", withExtension: "html", subdirectory: "ui/vendor") {
            v.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())   // local only
        }
        return v
    }

    func updateNSView(_ v: WKWebView, context: Context) {
        context.coordinator.pick = pick
        context.coordinator.show(source: source, empty: empty)
    }

    static func dismantleNSView(_ v: WKWebView, coordinator: Coordinator) {
        v.configuration.userContentController.removeScriptMessageHandler(forName: "topics")
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var pick: (String) -> Void
        weak var view: WKWebView?
        private var ready = false
        private var pending: [String: Any] = [:]
        init(pick: @escaping (String) -> Void) { self.pick = pick }

        func show(source: String?, empty: String?) {
            pending = ["src": source ?? "", "empty": empty ?? ""]
            flush()
        }

        private func flush() {
            guard ready, let v = view, let d = try? JSONSerialization.data(withJSONObject: pending),
                  let s = String(data: d, encoding: .utf8) else { return }
            v.evaluateJavaScript("window.show && window.show(\(s))")
        }

        func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let d = message.body as? [String: Any] else { return }
            if d["ready"] != nil { DispatchQueue.main.async { self.ready = true; self.flush() } }
            if let label = d["pick"] as? String { DispatchQueue.main.async { self.pick(label) } }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(action.request.url?.isFileURL == true || action.request.url?.scheme == "about" ? .allow : .cancel)
        }
    }
}
