import Foundation

// v0.17 Conversation map (owner's picks, 12 Dec 2026): History draws each talk's map natively from what the note
// already holds. The topic map the engine kept during the talk is saved in the note as one hidden JSON line
// (%% juno-topics {...} %%); the transcript gives every line's time; and after the talk the engine adds one more
// hidden line (%% juno-map-extra {...} %%: the Why/How ladder, suggested next questions, subjects). Everything
// below is plain parsing on the Mac's CPU: no engine, no model time.

struct CMDetail: Hashable {
    let kind: String   // "#" number, "r" reason, "?" open question, "d" decided
    let text: String
    let turn: Int
    var glyph: String { ["#": "#", "r": "→", "?": "?", "d": "✓"][kind] ?? "·" }
}

struct CMTopic: Identifiable, Hashable {
    let id: String
    let label: String
    let parent: String?
    var children: [String] = []
    var depth = 0
    let covered: Bool
    let turn: Int          // the turn it was talked about (or suggested, when not covered)
    var time: String?      // mm:ss of the line where it came up
    let details: [CMDetail]
    let question: String?
    let phase: String?

    /// The one figure a box shows: a number said about it, else the newest decision.
    var key: String {
        if let last = details.filter({ $0.kind == "#" }).map(\.turn).max(),
           let d = details.first(where: { $0.kind == "#" && $0.turn == last }) {
            return CMText.keyFigure(d.text)
        }
        return details.last(where: { $0.kind == "d" }).map { CMText.keyFigure($0.text) } ?? ""
    }
    var reason: String? { details.last(where: { $0.kind == "r" })?.text }
    var openQuestions: [String] { details.filter { $0.kind == "?" }.map(\.text) }
}

/// One step of a topic's thread (what was said on it, in order).
struct CMStep: Identifiable, Hashable {
    enum Kind: String { case you, juno, sub, open, unanswered }
    let id: String
    let kind: Kind
    let time: String?
    let title: String      // bold part (a subtopic's label) or empty
    let text: String
    var topicID: String?
}

struct CMLine: Hashable {
    let time: String
    let speaker: String
    let text: String
}

struct CMComparison: Identifiable, Hashable {
    let id: String
    let title: String
    let options: [String]
    let keys: [String]
    let values: [String: String]   // "option\u{1}key" -> value
    let time: String?
    let unverified: Bool
    let note: URL
    let noteDate: Date?
    func value(_ o: String, _ k: String) -> String? { values[o + "\u{1}" + k] }
}

struct CMExtra: Hashable {
    struct Rung: Hashable { let text: String; let src: String; var ask: Bool { src == "ask" } }
    struct How: Hashable { let text: String; let src: String; let kids: [String]; var ask: Bool { src == "ask" } }
    struct Ladder: Hashable { let topic: String; let why: [Rung]; let how: [How] }
    struct Next: Hashable { let q: String; let why: String; let from: String }
    var subjects: [String] = []
    var aim = ""
    var ladders: [Ladder] = []
    var next: [Next] = []
    var skipped = false
}

struct ConversationMap {
    let note: URL
    let date: Date?
    var topics: [String: CMTopic] = [:]
    var order: [String] = []
    var roots: [String] = []
    var turnTopic: [Int: String] = [:]
    var lines: [CMLine] = []
    var userTurnLines: [Int] = []          // index into lines of each mapped turn's user line
    var cells: [(o: String, k: String, v: String, turn: Int)] = []
    var extra: CMExtra?
    var hasMap: Bool { !topics.isEmpty }

    var covered: [CMTopic] { order.compactMap { topics[$0] }.filter(\.covered) }
    var open: [CMTopic] { order.compactMap { topics[$0] }.filter { !$0.covered } }

    // MARK: Parsing

    static func load(_ url: URL) -> ConversationMap {
        parse((try? String(contentsOf: url, encoding: .utf8)) ?? "", note: url, date: SessionNote.load(url).date)
    }

    static func parse(_ text: String, note: URL, date: Date?) -> ConversationMap {
        var m = ConversationMap(note: note, date: date)
        m.lines = transcript(text)
        m.extra = extra(text)
        guard let st = hiddenJSON(text, tag: "juno-topics") else { return m }
        let nodes = st["nodes"] as? [String: [String: Any]] ?? [:]
        let order = (st["order"] as? [String] ?? []).filter { nodes[$0] != nil }
        let maxTurn = st["turn"] as? Int ?? 0
        for (k, v) in (st["turn_topic"] as? [String: String] ?? [:]) { if let t = Int(k) { m.turnTopic[t] = v } }
        m.cells = (st["cells"] as? [[String: Any]] ?? []).compactMap { c in
            guard let o = c["o"] as? String, let k = c["k"] as? String, let v = c["v"] as? String, !v.isEmpty else { return nil }
            return (o.trimmingCharacters(in: .whitespaces), k.trimmingCharacters(in: .whitespaces), v.trimmingCharacters(in: .whitespaces), c["turn"] as? Int ?? 0)
        }
        // A suggestion skipped for four turns left the map during the talk (topic_map STALE_TURNS); keep that rule.
        func visible(_ n: [String: Any]) -> Bool {
            n["cov"] as? Int != nil || maxTurn - (n["sug"] as? Int ?? 0) < 4
        }
        for k in order {
            guard let n = nodes[k], visible(n), let label = n["l"] as? String, !label.isEmpty else { continue }
            let cov = n["cov"] as? Int
            let ds = (n["d"] as? [[String: Any]] ?? []).compactMap { d -> CMDetail? in
                guard let t = d["t"] as? String, !t.isEmpty else { return nil }
                return CMDetail(kind: d["k"] as? String ?? "#", text: t, turn: d["turn"] as? Int ?? 0)
            }
            var p = n["p"] as? String
            if let pp = p, nodes[pp] == nil || !visible(nodes[pp]!) { p = nil }
            m.topics[k] = CMTopic(id: k, label: label, parent: p, covered: cov != nil, turn: cov ?? (n["sug"] as? Int ?? 0),
                                  details: ds, question: n["q"] as? String, phase: n["w"] as? String)
            m.order.append(k)
        }
        // Parents that left the map: their children become roots.
        for k in m.order { if let p = m.topics[k]?.parent, m.topics[p] == nil { m.topics[k] = m.topics[k].map { t in
            CMTopic(id: t.id, label: t.label, parent: nil, covered: t.covered, turn: t.turn, details: t.details, question: t.question, phase: t.phase) } } }
        for k in m.order { if let p = m.topics[k]?.parent { m.topics[p]?.children.append(k) } }
        m.roots = m.order.filter { m.topics[$0]?.parent == nil }
        func setDepth(_ k: String, _ d: Int) { m.topics[k]?.depth = d; for c in m.topics[k]?.children ?? [] { setDepth(c, d + 1) } }
        for r in m.roots { setDepth(r, 0) }
        // Turn -> the user line it answered: the n-th user line that wasn't small talk (the engine skips small talk).
        m.userTurnLines = m.lines.indices.filter { m.lines[$0].speaker == "You" && !CMText.smallTalk(m.lines[$0].text) }
        for k in m.order { if let t = m.topics[k] { let tm = m.time(forTurn: t.turn, label: t.label); m.topics[k]?.time = tm } }
        return m
    }

    /// The time a topic came up: the reply of its turn (or the user line, for a suggestion).
    func time(forTurn turn: Int, label: String) -> String? {
        guard turn > 0 else { return nil }
        let i = min(turn, userTurnLines.count) - 1
        guard i >= 0 else { return lines.first?.time }
        return lines[userTurnLines[i]].time
    }

    func userLine(turn: Int) -> Int? {
        guard turn > 0, turn <= userTurnLines.count else { return nil }
        return userTurnLines[turn - 1]
    }

    static func transcript(_ text: String) -> [CMLine] {
        guard let r = text.range(of: "\n## Transcript") else { return [] }
        var body = text[r.upperBound...]
        if let e = body.range(of: "\n## ") { body = body[..<e.lowerBound] }
        var out: [CMLine] = []
        for raw in body.components(separatedBy: "\n") {
            guard raw.hasPrefix("**["), let close = raw.range(of: "] "), let colon = raw.range(of: ":**"),
                  close.upperBound <= colon.lowerBound else { continue }
            let time = String(raw[raw.index(raw.startIndex, offsetBy: 3)..<close.lowerBound])
            out.append(CMLine(time: time, speaker: String(raw[close.upperBound..<colon.lowerBound]),
                              text: String(raw[colon.upperBound...]).trimmingCharacters(in: .whitespaces)))
        }
        return out
    }

    static func hiddenJSON(_ text: String, tag: String) -> [String: Any]? {
        guard let a = text.range(of: "%% \(tag) {") else { return nil }
        let from = text.index(before: a.upperBound)
        guard let b = text.range(of: "} %%", range: from..<text.endIndex) else { return nil }
        let s = String(text[from...text.index(b.lowerBound, offsetBy: 0)])
        guard let d = s.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
    }

    static func extra(_ text: String) -> CMExtra? {
        guard let j = hiddenJSON(text, tag: "juno-map-extra") else { return nil }
        var e = CMExtra()
        e.skipped = j["skip"] as? Bool ?? false
        e.subjects = j["subjects"] as? [String] ?? []
        e.aim = j["aim"] as? String ?? ""
        e.ladders = (j["ladders"] as? [[String: Any]] ?? []).map { l in
            CMExtra.Ladder(topic: l["topic"] as? String ?? "",
                           why: (l["why"] as? [[String: Any]] ?? []).map { CMExtra.Rung(text: $0["t"] as? String ?? "", src: $0["src"] as? String ?? "inferred") },
                           how: (l["how"] as? [[String: Any]] ?? []).map { CMExtra.How(text: $0["t"] as? String ?? "", src: $0["src"] as? String ?? "inferred", kids: $0["kids"] as? [String] ?? []) })
        }
        e.next = (j["next"] as? [[String: Any]] ?? []).map { CMExtra.Next(q: $0["q"] as? String ?? "", why: $0["why"] as? String ?? "", from: $0["from"] as? String ?? "") }
        return e
    }

    // MARK: Derived views

    /// Topics in outline order (depth first), for one subject or all of them.
    func outline(root: String? = nil) -> [CMTopic] {
        var out: [CMTopic] = []
        func walk(_ k: String) { guard let t = topics[k] else { return }; out.append(t); t.children.forEach(walk) }
        (root.map { [$0] } ?? roots).forEach(walk)
        return out
    }

    func subtree(_ k: String) -> Set<String> {
        var s: Set<String> = [k]
        for c in topics[k]?.children ?? [] { s.formUnion(subtree(c)) }
        return s
    }

    /// Tiles: each subject and each topic directly under it (deeper topics live inside their tile).
    var tileIDs: [String] {
        roots.flatMap { r in [r] + (topics[r]?.children ?? []) }
    }

    /// The topics a tile holds: itself and everything under it that isn't a tile of its own.
    func tileMembers(_ k: String) -> Set<String> {
        let tiles = Set(tileIDs)
        var s: Set<String> = [k]
        func walk(_ x: String) { for c in topics[x]?.children ?? [] where !tiles.contains(c) { s.insert(c); walk(c) } }
        walk(k)
        return s
    }

    /// The tile's inside: what was said on this topic, in order, with times. Subtopics are their own steps.
    func thread(_ k: String) -> [CMStep] {
        let members = tileMembers(k)
        var turns = Set(turnTopic.filter { members.contains($0.value) }.map(\.key))
        for id in members { if let t = topics[id], t.covered { turns.insert(t.turn) } }
        var out: [CMStep] = []
        for turn in turns.sorted() {
            if let ui = userLine(turn: turn) {
                let u = lines[ui]
                out.append(CMStep(id: "u\(turn)", kind: .you, time: u.time, title: "", text: "You: " + CMText.short(u.text, 120)))
                if ui + 1 < lines.count, lines[ui + 1].speaker != "You" {
                    let j = lines[ui + 1]
                    out.append(CMStep(id: "j\(turn)", kind: .juno, time: j.time, title: "",
                                      text: AssistantName.current + ": " + CMText.short(CMText.firstSentences(j.text), 170)))
                }
            }
            for id in order where members.contains(id) && id != k {
                guard let t = topics[id], t.covered, t.turn == turn else { continue }
                let d = t.details.first { $0.kind == "#" } ?? t.details.first { $0.kind != "?" }
                out.append(CMStep(id: "s\(id)", kind: .sub, time: t.time, title: t.label, text: d.map { CMText.short($0.text, 90) } ?? "", topicID: id))
            }
        }
        for id in order where members.contains(id) {
            for q in topics[id]?.openQuestions ?? [] {
                out.append(CMStep(id: "q\(id)\(q.hashValue)", kind: .open, time: nil, title: "", text: q, topicID: id))
            }
        }
        if let u = unanswered, turns.contains(where: { _ in true }), k == lastTopic {
            out.append(CMStep(id: "na", kind: .unanswered, time: u.time, title: "", text: "You: " + CMText.short(u.text, 120)))
        }
        return out
    }

    /// The talk's last topic (where an unanswered question at the end belongs).
    var lastTopic: String? {
        guard let t = turnTopic.max(by: { $0.key < $1.key })?.value else { return roots.first }
        return tileIDs.first { tileMembers($0).contains(t) } ?? t
    }

    /// A question at the very end of the talk that never got an answer (asked, not on the map yet).
    var unanswered: CMLine? {
        guard let last = lines.last, last.speaker == "You", !CMText.smallTalk(last.text) else { return nil }
        return last
    }

    /// The comparisons in this talk, one per set of options weighed on the same points.
    func comparisons() -> [CMComparison] {
        var groups: [(opts: [String], turns: [Int])] = []
        for t in Set(cells.map(\.turn)).sorted() {
            let opts = Array(NSOrderedSet(array: cells.filter { $0.turn == t }.map(\.o))) as? [String] ?? []
            guard opts.count >= 2 else { continue }
            if let i = groups.firstIndex(where: { Set($0.opts) == Set(opts) || Set(opts).isSubset(of: Set($0.opts)) }) {
                groups[i].turns.append(t)
            } else {
                groups.append((opts, [t]))
            }
        }
        return groups.enumerated().map { gi, g in
            let cs = cells.filter { g.turns.contains($0.turn) }
            let keys = Array(NSOrderedSet(array: cs.map(\.k))) as? [String] ?? []
            var values: [String: String] = [:]
            for c in cs { values[c.o + "\u{1}" + c.k] = c.v }
            let first = g.turns.min() ?? 0
            let reply = userLine(turn: first).flatMap { $0 + 1 < lines.count ? lines[$0 + 1].text : nil } ?? ""
            let title = turnTopic[first].flatMap { topics[$0]?.label } ?? (g.opts.prefix(2).joined(separator: " or "))
            return CMComparison(id: "\(note.lastPathComponent)#\(gi)", title: title, options: g.opts, keys: Array(keys.prefix(6)),
                                values: values, time: time(forTurn: first, label: title),
                                unverified: CMText.unverified(reply), note: note, noteDate: date)
        }
    }

    /// A short list of a topic's facts, for "Continue in Talk" (Juno picks up with these).
    func facts(_ k: String) -> [String] {
        let members = tileMembers(k)
        var out: [String] = []
        for id in order where members.contains(id) {
            guard let t = topics[id] else { continue }
            for d in t.details where d.kind != "?" { out.append(id == k ? d.text : "\(t.label): \(d.text)") }
        }
        return Array(out.prefix(4))
    }

    var timedTopics: [CMTopic] {
        covered.sorted { ($0.turn, order.firstIndex(of: $0.id) ?? 0) < ($1.turn, order.firstIndex(of: $1.id) ?? 0) }
    }
}

// MARK: - Text helpers (ports of the engine's small rules)

enum CMText {
    static let smallTalkRx = try! NSRegularExpression(pattern: #"^\W*(hi|hey|hello|yo|thanks|thank you|cheers|ok(ay)?|cool|nice|great|awesome|bye|good (morning|afternoon|evening|night)|sure|yes|yeah|yep|no|nope|got it|i see|never ?mind|lol|haha|right)\W*$"#, options: [.caseInsensitive])
    static func smallTalk(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty || t.hasPrefix("(") { return true }
        if smallTalkRx.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil { return true }
        return t.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).count <= 2
    }

    static let numRx = try! NSRegularExpression(pattern: #"(?:[$€£¥₹]|\b(?:A|US|NZ|C)\$)\s?\d[\d,]*(?:\.\d+)?(?:\s?(?:k|m|bn|million|billion|trillion)\b)?|\b\d[\d,]*(?:\.\d+)?\s?(?:%|percent\b|per cent\b)|\b\d[\d,]*(?:\.\d+)?\s?(?:km|kg|hours?|minutes?|days?|weeks?|months?|years?|people|points?)\b"#, options: [.caseInsensitive])

    static func keyFigure(_ text: String) -> String {
        let t = text.replacingOccurrences(of: "`", with: "").replacingOccurrences(of: "*", with: "").trimmingCharacters(in: .whitespaces)
        let ms = numRx.matches(in: t, range: NSRange(t.startIndex..., in: t))
        guard let first = ms.first, let r = Range(first.range, in: t) else { return t.count <= 24 ? t : String(t.prefix(23)) + "…" }
        var k = String(t[r]).trimmingCharacters(in: .whitespaces)
        if ms.count > 1, let r2 = Range(ms[1].range, in: t) {
            let gap = t[r.upperBound..<r2.lowerBound].trimmingCharacters(in: .whitespaces)
            if ["to", "-", "–"].contains(gap) { k += "–" + t[r2].trimmingCharacters(in: .whitespaces) }
        }
        if t.lowercased().contains("below") && !k.hasPrefix("<") && k.hasSuffix("%") { k = "< " + k }
        return String(k.prefix(24))
    }

    static func short(_ s: String, _ n: Int) -> String {
        let t = s.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        guard t.count > n else { return t }
        let cut = t.prefix(n)
        return (cut.range(of: " ", options: .backwards).map { String(cut[..<$0.lowerBound]) } ?? String(cut)) + "…"
    }

    /// The reply without its "checking" opener: the first one or two sentences that say something.
    static func firstSentences(_ s: String) -> String {
        var t = s.components(separatedBy: "\n").first ?? s
        for opener in ["Checking the latest now.", "Checking now.", "Let me check.", "Good question."] {
            if t.hasPrefix(opener) { t = String(t.dropFirst(opener.count)).trimmingCharacters(in: .whitespaces) }
        }
        let parts = t.components(separatedBy: ". ")
        return parts.prefix(2).joined(separator: ". ")
    }

    static func unverified(_ reply: String) -> Bool {
        reply.range(of: #"(couldn't|could not|can't|cannot|unable to) (verify|check|confirm)|not verified|unverified|may not reflect"#,
                    options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func norm(_ s: String) -> String {
        s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func dayTime(_ d: Date?) -> String {
        guard let d else { return "" }
        let f = DateFormatter(); f.dateFormat = "EEE d MMM HH:mm"
        return f.string(from: d)
    }
    static func day(_ d: Date?) -> String {
        guard let d else { return "" }
        let f = DateFormatter(); f.dateFormat = "d MMM"
        return f.string(from: d)
    }
}

// MARK: - Index of every talk (past-talk links, History subjects)

/// What History needs to know about each note's map, read once per note and kept until the note changes.
struct CMNoteInfo {
    let url: URL
    let date: Date?
    let labels: [String]          // topic labels, normalised
    let multiWordIDs: Set<String> // topic ids with two or more words ("labor_force"): the notes' topic keys
    let roots: [String]           // the subjects' own labels (display form)
    let subjects: [String]        // from the engine's extras, when it wrote them
    let recap: String             // one line: the talk's key figures or first question
    let comparisons: Int
    var shortTopics: [String] = []   // v0.17.2: the calendar's name for a talk ("Employment market · News sources")
}

@MainActor
final class ConversationIndex: ObservableObject {
    static let shared = ConversationIndex()
    @Published private(set) var infos: [URL: CMNoteInfo] = [:]
    private var stamps: [URL: Date] = [:]

    func refresh(_ entries: [HistoryEntry]) {
        var next: [URL: CMNoteInfo] = [:]
        for e in entries {
            let u = e.note.url
            let mod = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if let i = infos[u], stamps[u] == mod { next[u] = i; continue }
            let text = (try? String(contentsOf: u, encoding: .utf8)) ?? ""
            let m = ConversationMap.parse(text, note: u, date: e.note.date)
            let recap = m.covered.compactMap { t in t.key.isEmpty ? nil : "\(t.label) \(t.key)" }.prefix(3).joined(separator: ", ")
            next[u] = CMNoteInfo(url: u, date: e.note.date, labels: m.order.compactMap { m.topics[$0] }.filter(\.covered).map { CMText.norm($0.label) },
                                 multiWordIDs: Set(m.order.filter { $0.contains("_") }), roots: m.roots.compactMap { m.topics[$0]?.label },
                                 subjects: m.extra?.subjects ?? [], recap: recap.isEmpty ? CMText.short(e.firstLine, 90) : recap,
                                 comparisons: m.comparisons().count,
                                 shortTopics: Self.shortTopics(m))
            stamps[u] = mod
        }
        infos = next
    }

    /// A talk in two short topics: its subjects first, then the topics under them that were talked about.
    static func shortTopics(_ m: ConversationMap) -> [String] {
        let main = m.covered.filter { $0.depth <= 1 }.sorted { ($0.depth, $0.turn) < ($1.depth, $1.turn) }
        var out: [String] = []
        for t in main where !out.contains(where: { CMText.norm($0) == CMText.norm(t.label) }) {
            out.append(CMText.short(t.label, 24))
            if out.count == 2 { break }
        }
        return out
    }

    /// Earlier talks that had this exact topic (same label, or the same multi-word topic key), newest first, at most two.
    func pastLinks(label: String, id: String, before date: Date?, excluding url: URL) -> [CMNoteInfo] {
        let n = CMText.norm(label)
        guard n.count > 2 else { return [] }
        return infos.values
            .filter { $0.url != url && ($0.date ?? .distantPast) < (date ?? .distantFuture) }
            .filter { $0.labels.contains(n) || (id.contains("_") && $0.multiWordIDs.contains(id)) }
            .sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
            .prefix(2).map { $0 }
    }
}
