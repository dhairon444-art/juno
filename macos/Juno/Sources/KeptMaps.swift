import AppKit
import SwiftUI

// v0.17 Kept maps (owner, 12 Dec 2026): a conversation map dragged out of History (or kept with "Keep as panel")
// becomes a panel in the movable panel system: left, right or bottom, like Tasks or Day. Several can be kept at
// once. Each shows its talk and date, opens full size in History with a click, and goes away with ×. Kept maps
// stay after a restart until removed (owner's answer: no clearing at midnight). "Reset layout" leaves them alone.
// A kept map is the talk's map as saved in its note, so it changes only if that talk is continued; a snapshot is
// kept too, in case the note is moved or deleted.

struct KeptMap: Codable, Identifiable, Equatable {
    let id: String          // the panel's raw id: "map:" + a short random key
    var notePath: String
    var title: String
    var date: Date?
    var view: String        // map, table or timeline
    var snapshot: String    // the note's map lines and transcript, for when the note is gone
    var panelID: PanelID { PanelID(rawValue: id) ?? .topics }
}

@MainActor
final class KeptMapStore: ObservableObject {
    static let shared = KeptMapStore()
    @Published private(set) var maps: [KeptMap] = KeptMapStore.read()
    private var pending: [String: KeptMap] = [:]

    nonisolated static var fileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Juno", isDirectory: true)
        let test = UserDefaults.standard.string(forKey: "JunoKeptMapsFile")   // test copies keep their own
        return test.map { URL(fileURLWithPath: $0) } ?? dir.appendingPathComponent("kept-maps.json")
    }
    nonisolated static func read() -> [KeptMap] {
        guard let d = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder().decode([KeptMap].self, from: d)) ?? []
    }
    /// For the panel layout (not on the main actor): which kept maps exist, and their titles.
    nonisolated static func savedIDs() -> Set<String> { Set(read().map(\.id)) }
    nonisolated static func savedTitle(_ raw: String) -> String? { read().first { $0.id == raw }?.title }

    private func save() {
        try? FileManager.default.createDirectory(at: Self.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(maps) { try? d.write(to: Self.fileURL, options: .atomic) }
        Self.titles = Dictionary(uniqueKeysWithValues: maps.map { ($0.id, $0.title) })
    }
    /// Titles for PanelID.title (read from any thread; refreshed on every save).
    nonisolated(unsafe) static var titles: [String: String] = Dictionary(uniqueKeysWithValues: read().map { ($0.id, $0.title) })

    func record(_ id: String) -> KeptMap? { maps.first { $0.id == id } }

    static func snapshot(_ url: URL) -> String {
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        var out: [String] = []
        for tag in ["juno-topics", "juno-map-extra"] {
            if let r = text.range(of: "%% \(tag) {"), let e = text.range(of: "} %%", range: r.upperBound..<text.endIndex) {
                out.append(String(text[r.lowerBound..<e.upperBound]))
            }
        }
        if let t = text.range(of: "\n## Transcript") {
            var body = String(text[t.lowerBound...])
            if let n = body.range(of: "\n## ", range: body.index(body.startIndex, offsetBy: 3)..<body.endIndex) { body = String(body[..<n.lowerBound]) }
            out.append(String(body.prefix(40_000)))
        }
        return out.joined(separator: "\n")
    }

    /// The id a drag out of History carries. Dropping it on a panel column keeps the map (see PanelLayout.move);
    /// a map that is already kept moves instead of being kept twice.
    func pendingID(for m: ConversationMap, title: String, view: String) -> String {
        if let k = maps.first(where: { $0.notePath == m.note.path }) { return k.id }
        if let p = pending.values.first(where: { $0.notePath == m.note.path }) { return p.id }
        let id = PanelID.keptPrefix + String(UUID().uuidString.prefix(8)).lowercased()
        pending[id] = KeptMap(id: id, notePath: m.note.path, title: Self.shortTitle(title), date: m.date,
                              view: view == "table" || view == "timeline" ? view : "map", snapshot: Self.snapshot(m.note))
        return id
    }

    /// Called when a kept-map id lands in the layout: the pending record becomes a kept map.
    func ensure(_ raw: String) {
        guard record(raw) == nil, let p = pending.removeValue(forKey: raw) else { return }
        maps.append(p)
        save()
    }

    func keep(_ m: ConversationMap, title: String, view: String) {
        let id = pendingID(for: m, title: title, view: view)
        if let pid = PanelID(rawValue: id) { PanelLayout.shared.move(pid, to: .right) }
    }

    func forget(_ raw: String) {
        maps.removeAll { $0.id == raw }
        save()
    }

    func setView(_ raw: String, _ view: String) {
        guard let i = maps.firstIndex(where: { $0.id == raw }) else { return }
        maps[i].view = view
        save()
    }

    /// The map as it is now: from its note, else from the snapshot.
    func load(_ k: KeptMap) -> ConversationMap {
        let u = URL(fileURLWithPath: k.notePath)
        if FileManager.default.fileExists(atPath: u.path) { return ConversationMap.load(u) }
        return ConversationMap.parse(k.snapshot, note: u, date: k.date)
    }

    static func shortTitle(_ s: String) -> String {
        let t = s.replacingOccurrences(of: "Today's news → ", with: "")
        return t.count <= 28 ? t : String(t.prefix(27)).trimmingCharacters(in: .whitespaces) + "…"
    }
}

/// What a kept map panel shows: when and where it came from, then a small map, table or timeline.
struct KeptMapPanelBody: View {
    let id: PanelID
    @ObservedObject private var store = KeptMapStore.shared
    @EnvironmentObject var ui: UIState
    @State private var hovered: String?

    var body: some View {
        if let k = store.record(id.rawValue) {
            let m = store.load(k)
            let gone = !FileManager.default.fileExists(atPath: k.notePath)
            VStack(alignment: .leading, spacing: 8) {
                Button { open(k) } label: {
                    Text("Kept · \(CMText.dayTime(k.date ?? m.date))" + (gone ? " · the note was moved" : " · click to open"))
                        .font(.system(size: 10.5)).foregroundStyle(Mono.muted)
                }
                .buttonStyle(.plain)
                Group {
                    switch k.view {
                    case "table": CMTableView(map: m, compact: true)
                    case "timeline": CMTimelineView(map: m, compact: true)
                    default:
                        ScrollView(.horizontal, showsIndicators: false) {
                            VStack(alignment: .leading, spacing: 10) {
                                ForEach(m.roots, id: \.self) { r in
                                    CMTree(map: m, root: r, hovered: $hovered, boxW: 128, boxH: 26, gapX: 22, gapY: 6, compact: true) { open(k) }
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { open(k) }
                if !m.hasMap { Text("This talk has no map yet.").font(.system(size: 11)).foregroundStyle(Mono.faint) }
            }
            .help("Click to open this map full size in History")
        } else {
            Text("This map is no longer kept.").font(.system(size: 11.5)).foregroundStyle(Mono.muted)
        }
    }

    private func open(_ k: KeptMap) {
        HistoryStore.shared.focus = URL(fileURLWithPath: k.notePath)
        ui.tab = .history
    }
}

/// The kept map's own items in its panel's "More" menu.
struct KeptMapMenuItems: View {
    let id: PanelID
    @ObservedObject private var store = KeptMapStore.shared
    @EnvironmentObject var ui: UIState
    @EnvironmentObject var web: WebController
    var body: some View {
        if let k = store.record(id.rawValue) {
            Button("Open in History") { HistoryStore.shared.focus = URL(fileURLWithPath: k.notePath); ui.tab = .history }
            Button("Continue in Talk") { ConversationTalk.shared.continueTalk(store.load(k), web: web) }
            Menu("Switch view") {
                ForEach([("map", "Map"), ("table", "Table"), ("timeline", "Timeline")], id: \.0) { v in
                    Button { store.setView(k.id, v.0) } label: { Label(v.1, systemImage: k.view == v.0 ? "checkmark" : "") }
                }
            }
            Divider()
        }
    }
}

// MARK: - Subjects (History tabs)

/// History's subject tabs: the subjects the engine named after each talk (it reuses names it has used before), else
/// the map's own top topics. A talk can sit under two subjects. Subjects with one talk fold into "Other" until a
/// second talk arrives. Subjects can be renamed or merged from the tab's menu (kept per Mac).
@MainActor
final class SubjectIndex: ObservableObject {
    static let shared = SubjectIndex()
    static let other = "Other"
    @Published var aliases: [String: String] = UserDefaults.standard.dictionary(forKey: "junoSubjectAliases") as? [String: String] ?? [:] {
        didSet { UserDefaults.standard.set(aliases, forKey: "junoSubjectAliases"); rebuild() }
    }
    @Published private(set) var tabs: [(name: String, count: Int)] = []
    private var raw: [URL: [String]] = [:]
    private var folded: [URL: [String]] = [:]

    func canonical(_ s: String) -> String {
        var name = s.trimmingCharacters(in: .whitespaces)
        var hops = 0
        while let a = aliases[name.lowercased()], a.lowercased() != name.lowercased(), hops < 6 { name = a; hops += 1 }
        return name.prefix(1).uppercased() + name.dropFirst()
    }

    func refresh(_ infos: [URL: CMNoteInfo]) {
        raw = infos.mapValues { i in Array((i.subjects.isEmpty ? i.roots : i.subjects).prefix(2)) }
        rebuild()
    }

    private func rebuild() {
        var byKey: [String: (name: String, urls: Set<URL>)] = [:]
        var canon: [URL: [String]] = [:]
        for (u, ss) in raw {
            var names: [String] = []
            for s in ss {
                let c = canonical(s)
                let k = CMText.norm(c)
                guard !k.isEmpty, !names.contains(where: { CMText.norm($0) == k }) else { continue }
                names.append(byKey[k]?.name ?? c)
                byKey[k, default: (c, [])].urls.insert(u)
            }
            canon[u] = names
        }
        let keep = Set(byKey.filter { $0.value.urls.count >= 2 }.map(\.value.name))
        folded = canon.mapValues { ns in
            let k = ns.filter { keep.contains($0) }
            return k.isEmpty ? [Self.other] : k
        }
        var counts: [String: Int] = [:]
        for ns in folded.values { for n in ns { counts[n, default: 0] += 1 } }
        tabs = counts.filter { $0.key != Self.other }.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map { ($0.key, $0.value) }
            + (counts[Self.other].map { [(Self.other, $0)] } ?? [])
    }

    /// The subjects a talk is under (after folding), or "Other".
    func subjects(for u: URL) -> [String] { folded[u] ?? [Self.other] }
    func contains(_ u: URL, _ subject: String) -> Bool { subjects(for: u).contains(subject) }

    func rename(_ from: String, to: String) {
        let t = to.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, t.lowercased() != from.lowercased() else { return }
        aliases[from.lowercased()] = t
    }
    func merge(_ from: String, into: String) { aliases[from.lowercased()] = into }
}
