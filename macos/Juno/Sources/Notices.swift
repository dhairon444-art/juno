import AppKit
import Combine
import SwiftUI

// v0.18 Notifications (owner's pick B "Digest", 12 Dec 2026). One panel keeps what Juno's engine and models produce
// that used to vanish (a 6-second receipt, a one-bit "unread" on the Island) or sit in the Tasks list: a one-line
// summary of what changed since you last looked, then piles grouped by source. Never spoken, no sound, no macOS
// banner. While a turn is under way normal items are held until it ends; serious problems (a model failing, memory
// critical, a voice fallback) show at once, as a small card in Talk that one click hides. The Island's voice line
// brightens once when something arrives and a small dot stays until the panel is seen. Kept 7 days, on this Mac.
// No proactive "Juno noticed" source: the owner left that out for now.

enum NoticeSource: String, Codable, CaseIterable {
    case needs, problem, thinker, filed, checkin, receipt
    var title: String {
        switch self {
        case .needs: return "Needs you"
        case .problem: return "Problem"
        case .thinker: return "Thinker"
        case .filed: return "Reminders · Calendar"
        case .checkin: return "Check-in"
        case .receipt: return "Receipts"
        }
    }
    var symbol: String {
        switch self {
        case .needs: return "questionmark.circle"
        case .problem: return "exclamationmark.triangle"
        case .thinker: return "checkmark.circle"
        case .filed: return "calendar"
        case .checkin: return "sun.max"
        case .receipt: return "text.badge.checkmark"
        }
    }
}

/// What a click on the item opens.
enum NoticeAction: String, Codable { case talk, calendar, journal, model, memory, voice }

struct Notice: Codable, Identifiable, Equatable {
    var id = UUID()
    var at = Date()
    var source: NoticeSource
    var title: String
    var detail: String?
    /// The row's glyph when it differs from the pile's (a web search in the Thinker pile: a globe).
    var symbol: String?
    var action: NoticeAction = .talk
    /// Shown even while talking (a model failing, memory critical, a voice fallback).
    var serious = false
    /// A problem that cleared itself, or a question answered: grey, "resolved", no longer counted.
    var resolved = false
    var seen = false
    /// Merges repeats: "model", "memory", "voice", "task:12", "overdue".
    var key: String?
    /// Filed automatically: Undo stays on the row while the engine still allows it.
    var undo = false
    /// Filed items ("Reminders: Call the bank"), merged within a minute.
    var lines: [String] = []
}

@MainActor
final class NoticeStore: ObservableObject {
    static let shared = NoticeStore()
    static let hideSeriousKey = "junoNoticesHideSeriousInTalk"
    static let keepDays = 7.0

    /// Newest first.
    @Published private(set) var items: [Notice] = []
    /// Normal items that arrived during a turn: they land when it ends.
    @Published private(set) var held: [Notice] = []
    /// When the panel was last seen, and the look before it (what the summary counts from).
    @Published private(set) var lastLooked: Date?
    @Published private(set) var since: Date?
    /// Bumped when something lands: the Island's voice line brightens once.
    @Published private(set) var pulse = 0
    /// Serious cards hidden in Talk with one click.
    @Published var hiddenCards: Set<UUID> = []
    @Published private(set) var busy = false
    /// Screenshots: the sample list stays as loaded.
    private(set) var demoFrozen = false

    private var bag = Set<AnyCancellable>()
    private var started = false
    private var taskSnapshot: [Int: (JTStatus, String?)]?
    private var filedCount = 0
    private var overdueSeen: Set<String>?
    private var releaseWork: DispatchWorkItem?
    private var memoryWork: DispatchWorkItem?
    private var panelsShowing = 0
    private var saveWork: DispatchWorkItem?

    private struct File: Codable { var items: [Notice]; var lastLooked: Date?; var overdueSeen: [String]? }

    /// The owner's Juno keeps notices.json next to tasks.json; a test copy keeps its own, and demo runs keep nothing.
    private static var url: URL? {
        if UserDefaults.standard.string(forKey: "JunoDemo") != nil { return nil }
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Juno")
        let id = Bundle.main.bundleIdentifier ?? "local.personaplex.juno"
        return dir.appendingPathComponent(id == "local.personaplex.juno" ? "notices.json" : "notices-\(id).json")
    }

    init() {
        guard let u = Self.url, let d = try? Data(contentsOf: u) else { return }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        guard let f = try? dec.decode(File.self, from: d) else { return }
        items = f.items
        lastLooked = f.lastLooked
        since = f.lastLooked
        overdueSeen = f.overdueSeen.map(Set.init)
        prune()
    }

    // MARK: counts

    /// New since the look before this one (bold rows, the header's "3 new", the summary).
    func isNew(_ n: Notice) -> Bool { !n.resolved && n.at > (since ?? .distantPast) }
    var newCount: Int { items.filter(isNew).count }
    /// Not seen yet: the Island's dot (only while the panel is somewhere in the layout, or there is nothing to see).
    var unseen: Int { items.filter { !$0.seen && !$0.resolved }.count }
    var islandDot: Bool { unseen > 0 && PanelLayout.shared.side(of: .notices) != nil }

    /// The serious card shown in Talk during a conversation (newest unresolved, not hidden).
    var talkCard: Notice? {
        guard !UserDefaults.standard.bool(forKey: Self.hideSeriousKey) else { return nil }
        return items.first { $0.serious && !$0.resolved && !hiddenCards.contains($0.id) && Date().timeIntervalSince($0.at) < 15 * 60 }
    }

    // MARK: wiring

    /// Called once at launch: listens to the engine's state, the task list, filing, receipts, the model and memory.
    func start(web: WebController, model: ModelProcess) {
        guard !started else { return }
        started = true
        // Busy from the first words heard until the turn is done; held items land once it stays quiet (the same
        // 1.5 s the task list waits before closing a turn).
        Publishers.CombineLatest(web.$live, web.$state)
            .receive(on: RunLoop.main)
            .sink { [weak self] live, state in self?.engine(live: live, state: state) }
            .store(in: &bag)
        TaskBook.shared.$tasks
            .receive(on: RunLoop.main)
            .sink { [weak self] tasks in self?.tasksChanged(tasks) }
            .store(in: &bag)
        filedCount = web.filed.count
        web.$filed
            .receive(on: RunLoop.main)
            .sink { [weak self, weak web] list in
                // Read after the event handler has finished (auto-filing and Undo are set after the list).
                DispatchQueue.main.async { if let web { self?.filedChanged(list, web: web) } }
            }
            .store(in: &bag)
        web.$receipt
            .compactMap { $0 }
            .receive(on: RunLoop.main)
            .sink { [weak self] r in self?.receiptShown(r) }
            .store(in: &bag)
        model.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] s in self?.modelState(s) }
            .store(in: &bag)
        RAMMonitor.shared.$level
            .receive(on: RunLoop.main)
            .sink { [weak self] l in self?.memoryLevel(l) }
            .store(in: &bag)
        AssistantStore.shared.$tasks
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in DispatchQueue.main.async { self?.overdueChanged() } }
            .store(in: &bag)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.lookIfShowing() }
            .store(in: &bag)
        NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.lookIfShowing() }
            .store(in: &bag)
    }

    private func engine(live: Bool, state: TalkState) {
        if demoFrozen { return }
        let working: Set<TalkState> = [.hearing, .thinking, .checking, .working, .speaking]
        if live && working.contains(state) {
            releaseWork?.cancel(); releaseWork = nil
            if !busy { busy = true }
            return
        }
        guard busy, releaseWork == nil else { return }
        let w = DispatchWorkItem { [weak self] in self?.releaseWork = nil; self?.release() }
        releaseWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + (live ? 1.5 : 0.2), execute: w)
    }

    /// The turn has ended: held items land, with one pulse.
    private func release() {
        busy = false
        guard !held.isEmpty else { return }
        let landing = held
        held = []
        for n in landing.reversed() { insert(n) }
        land()
    }

    // MARK: adding

    func add(_ n: Notice) {
        if demoFrozen { return }
        if let k = n.key, merge(key: k, with: n) { return }
        if n.source == .filed, mergeFiled(n) { return }
        if busy && !n.serious {
            held.insert(n, at: 0)
            return
        }
        insert(n)
        if !busy || n.serious { land() }
    }

    private func insert(_ n: Notice) {
        items.insert(n, at: 0)
        items.sort { $0.at > $1.at }
        prune()
        save()
    }

    /// Something landed: the Island pulses (not while a turn is under way), and a showing panel marks it seen.
    private func land() {
        if !busy { pulse += 1 }
        if panelsShowing > 0 && Self.mainWindowVisible {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.markSeen() }
        }
    }

    /// A repeat of an open problem or question updates it instead of adding a second one.
    private func merge(key: String, with n: Notice) -> Bool {
        if let i = items.firstIndex(where: { $0.key == key && !$0.resolved }) {
            items[i].at = n.at; items[i].title = n.title; items[i].detail = n.detail; items[i].seen = false
            items.sort { $0.at > $1.at }
            save()
            land()
            return true
        }
        if let i = held.firstIndex(where: { $0.key == key }) { held[i] = n; return true }
        return false
    }

    /// "Filed 2 reminders" + "Filed 1 event" within a minute become "Filed 2 reminders, 1 event".
    private func mergeFiled(_ n: Notice) -> Bool {
        func fold(_ old: inout Notice) {
            old.lines += n.lines
            old.title = Self.filedTitle(old.lines)
            old.detail = Self.filedDetail(old.lines)
            old.undo = old.undo || n.undo
            old.at = n.at
            old.seen = false
        }
        if let i = held.firstIndex(where: { $0.source == .filed && !$0.lines.isEmpty && n.at.timeIntervalSince($0.at) < 60 }) {
            fold(&held[i]); return true
        }
        if let i = items.firstIndex(where: { $0.source == .filed && !$0.lines.isEmpty && !$0.seen && n.at.timeIntervalSince($0.at) < 60 }) {
            fold(&items[i]); items.sort { $0.at > $1.at }; save(); land(); return true
        }
        return false
    }

    func resolve(key: String, note: String? = nil) {
        var changed = false
        for i in items.indices where items[i].key == key && !items[i].resolved {
            items[i].resolved = true
            if let note { items[i].detail = note }
            changed = true
        }
        held.removeAll { $0.key == key }
        if changed { save() }
    }

    // MARK: sources

    private func tasksChanged(_ tasks: [JTask]) {
        let now = Dictionary(tasks.map { ($0.id, ($0.status, $0.question?.answer)) }, uniquingKeysWith: { a, _ in a })
        defer { taskSnapshot = now }
        guard let before = taskSnapshot else { return }   // the list as loaded at launch: nothing new
        for t in tasks {
            let old = before[t.id]
            // A question or confirmation waiting for an answer.
            if t.status == .needs, let q = t.question, q.answer == nil, old?.0 != .needs {
                add(Notice(source: .needs, title: q.text, detail: q.confirm ? "Waiting for a yes or no" : (q.options.isEmpty ? nil : q.options.joined(separator: " · ")),
                           symbol: "questionmark.circle", key: "task:\(t.id)"))
            }
            if t.question?.answer != nil, old?.1 == nil, old?.0 == .needs {
                resolve(key: "task:\(t.id)", note: "Answered: \(t.question?.answer ?? "")")
            }
            // Work that has finished.
            guard t.status == .closed, old?.0 != .closed else { continue }
            if old == nil && t.kind != "checkin" { continue }   // closed as it was made (a note filed): the filing says it
            switch t.kind {
            case "thinker":
                add(Notice(source: .thinker, title: "Ready: \(t.title)", detail: Self.short(t.result), key: nil))
            case "web":
                add(Notice(source: .thinker, title: "Search finished: \(t.title)", detail: Self.short(t.result), symbol: "globe"))
            case "checkin":
                let brief = t.title.lowercased().contains("morning")
                add(Notice(source: .checkin, title: brief ? "Your morning brief is ready" : "Your evening wrap-up is ready",
                           detail: brief ? "Today's reminders and calendar, ready to discuss" : "The day's summary, in today's journal note"))
            default: break
            }
        }
    }

    private func filedChanged(_ list: [PlanItem], web: WebController) {
        defer { filedCount = list.count }
        guard list.count > filedCount else { return }
        let fresh = list[filedCount...].filter { $0.ok == true }
        guard !fresh.isEmpty else { return }
        let lines = fresh.map { "\($0.destination.isEmpty ? "Notes" : $0.destination): \($0.text)" }
        let auto = web.canUndo && !web.autoFiled.isEmpty
        add(Notice(source: .filed, title: Self.filedTitle(lines), detail: Self.filedDetail(lines), action: .calendar, undo: auto, lines: lines))
    }

    private func receiptShown(_ r: String) {
        if r.hasPrefix("Undone") {
            if let i = items.firstIndex(where: { $0.source == .filed && $0.undo }) {
                items[i].undo = false
                items[i].title = "Undone: " + items[i].title
                save()
            }
            add(Notice(source: .filed, title: r, action: .calendar))
            return
        }
        add(Notice(source: .receipt, title: r, action: .journal))
    }

    private var modelFailed = false
    private func modelState(_ s: ModelProcess.State) {
        switch s {
        case .failed(let msg):
            modelFailed = true
            let first = msg.split(separator: "\n").first.map(String.init) ?? msg
            add(Notice(source: .problem, title: "The model could not run", detail: String(first.prefix(140)),
                       symbol: "exclamationmark.triangle", action: .model, serious: true, key: "model"))
        case .ready:
            if modelFailed { modelFailed = false; resolve(key: "model", note: "Loaded again") }
        default: break
        }
    }

    private func memoryLevel(_ l: RAMMonitor.Level) {
        memoryWork?.cancel(); memoryWork = nil
        switch l {
        case .heavy:
            // Only when it stays critical for a few seconds (a spike while a model loads is normal).
            let w = DispatchWorkItem { [weak self] in
                guard RAMMonitor.shared.level == .heavy else { return }
                let r = RAMMonitor.shared.reading
                self?.add(Notice(source: .problem, title: "Memory is critical",
                                 detail: String(format: "%.1f of %.0f GB in use. Closing apps or a smaller brain helps.", r.usedGB, r.totalGB),
                                 symbol: "memorychip", action: .memory, serious: true, key: "memory"))
            }
            memoryWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: w)
        case .normal:
            resolve(key: "memory", note: "Back to normal")
        case .tight: break
        }
    }

    /// The engine spoke with another voice because the chosen one didn't load (event voice_fallback).
    func voiceFallback(voice: String, reason: String) {
        add(Notice(source: .problem, title: "Voice fell back: \(voice) didn't load", detail: "\(reason.prefix(120)). Using the standard voice for now.",
                   symbol: "waveform.badge.exclamationmark", action: .voice, serious: true, key: "voice"))
    }

    /// Reminders that have just gone overdue (one notice for the lot). The first run only learns what is already late.
    private func overdueChanged() {
        let late = AssistantStore.shared.overdue
        let ids = Set(late.map(\.id))
        guard let seenBefore = overdueSeen else { overdueSeen = ids; save(); return }
        let fresh = late.filter { !seenBefore.contains($0.id) }
        overdueSeen = seenBefore.intersection(ids).union(ids)
        guard !fresh.isEmpty else { return }
        save()
        add(Notice(source: .filed, title: fresh.count == 1 ? "Overdue: \(fresh[0].title)" : "\(fresh.count) reminders are overdue",
                   detail: fresh.count == 1 ? fresh[0].list : fresh.map(\.title).joined(separator: ", "),
                   symbol: "clock.badge.exclamationmark", action: .talk, key: "overdue"))
    }

    // MARK: seeing

    static var mainWindowVisible: Bool {
        NSApp.windows.contains { !($0 is NSPanel) && $0.title == "Juno" && $0.isVisible && $0.occlusionState.contains(.visible) }
    }

    func panelAppeared() { panelsShowing += 1; lookIfShowing() }
    func panelDisappeared() { panelsShowing = max(0, panelsShowing - 1) }

    private func lookIfShowing() {
        guard panelsShowing > 0, Self.mainWindowVisible, NSApp.isActive || UserDefaults.standard.string(forKey: "JunoDemo") != nil else { return }
        guard unseen > 0 || lastLooked == nil else { return }
        // The summary counts from the look before this one, so what just arrived still reads as new.
        since = lastLooked
        lastLooked = Date()
        markSeen()
    }

    private func markSeen() {
        guard items.contains(where: { !$0.seen }) else { return }
        for i in items.indices { items[i].seen = true }
        if lastLooked == nil { lastLooked = Date() }
        save()
    }

    // MARK: removing

    func dismiss(_ source: NoticeSource) { items.removeAll { $0.source == source }; save() }
    func dismiss(_ id: UUID) { items.removeAll { $0.id == id }; save() }
    func clearAll() { items = []; save() }

    private func prune() {
        let cutoff = Date().addingTimeInterval(-Self.keepDays * 86400)
        items.removeAll { $0.at < cutoff }
        if items.count > 400 { items = Array(items.prefix(400)) }
    }

    private func save() {
        guard let u = Self.url else { return }
        saveWork?.cancel()
        let snapshot = File(items: items, lastLooked: lastLooked, overdueSeen: overdueSeen.map { Array($0) })
        let w = DispatchWorkItem {
            let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
            guard let d = try? enc.encode(snapshot) else { return }
            try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? d.write(to: u, options: .atomic)
        }
        saveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: w)
    }

    // MARK: text

    static func short(_ s: String?) -> String? {
        guard let s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        let one = s.replacingOccurrences(of: "\n", with: " ")
        return one.count > 140 ? String(one.prefix(137)) + "…" : one
    }

    static func filedTitle(_ lines: [String]) -> String {
        var r = 0, e = 0, o = 0
        for l in lines {
            let d = l.lowercased()
            if d.hasPrefix("reminder") { r += 1 } else if d.hasPrefix("calendar") || d.hasPrefix("event") { e += 1 } else { o += 1 }
        }
        var parts: [String] = []
        if r > 0 { parts.append("\(r) reminder" + (r == 1 ? "" : "s")) }
        if e > 0 { parts.append("\(e) event" + (e == 1 ? "" : "s")) }
        if o > 0 { parts.append("\(o) note" + (o == 1 ? "" : "s")) }
        return "Filed " + (parts.isEmpty ? "\(lines.count) items" : parts.joined(separator: ", "))
    }

    static func filedDetail(_ lines: [String]) -> String? {
        let texts = lines.map { l in l.split(separator: ":", maxSplits: 1).last.map { $0.trimmingCharacters(in: .whitespaces) } ?? l }
        return texts.isEmpty ? nil : texts.joined(separator: " · ")
    }

    // MARK: screenshots and UI checks (-JunoNoticesDemo idle|talking)

    func loadDemo(_ name: String) {
        let now = Date()
        func ago(_ m: Double) -> Date { now.addingTimeInterval(-m * 60) }
        let seenAt = ago(36)
        lastLooked = seenAt
        since = seenAt
        items = [
            Notice(at: ago(3), source: .needs, title: "Which hotel should I hold?", detail: "Harbour View · Quay Grand · The Rocks Inn", symbol: "questionmark.circle", key: "task:41"),
            Notice(at: ago(6), source: .thinker, title: "Ready: hotel comparison near Circular Quay", detail: "4 found; Harbour View is the best value for Saturday."),
            Notice(at: ago(28), source: .thinker, title: "Search finished: Opal fares 2027", detail: "Fares rise 3.2% from 2 February.", symbol: "globe", seen: true),
            Notice(at: ago(20), source: .problem, title: "The model could not run", detail: "Gemma 12B needs about 9 GB; Juno switched to the 4B brain.", symbol: "exclamationmark.triangle", action: .model, serious: true, key: "model"),
            Notice(at: ago(57), source: .filed, title: "Filed 2 reminders, 1 event", detail: "Call the bank · Renew passport · Dinner with Sam, Fri 7 pm", action: .calendar, undo: true,
                   lines: ["Reminders: Call the bank", "Reminders: Renew passport", "Calendar: Dinner with Sam"]),
            Notice(at: ago(70), source: .receipt, title: "Noted for your journal: tired but hopeful", action: .journal, seen: true),
            Notice(at: ago(74), source: .receipt, title: "Tracking: run", action: .journal, seen: true),
            Notice(at: ago(164), source: .checkin, title: "Your morning brief is ready", detail: "3 meetings, 2 reminders due today", seen: true),
        ]
        items[2].seen = true
        if name == "talking" {
            busy = true
            held = [Notice(at: ago(0.5), source: .thinker, title: "Search finished: ferry times", symbol: "globe"),
                    Notice(at: ago(1), source: .receipt, title: "Tracking: water")]
            items.insert(Notice(at: ago(0.3), source: .problem, title: "Voice fell back: Breeze didn't load",
                                detail: "Only 1.8 GB free. Using the standard voice for now.", symbol: "waveform.badge.exclamationmark",
                                action: .voice, serious: true, key: "voice"), at: 0)
        }
        if name == "empty" { items = []; lastLooked = nil; since = nil }
        demoFrozen = true
    }
}

// MARK: - The panel (Digest)

struct NoticesPanel: View {
    @ObservedObject private var store = NoticeStore.shared
    @EnvironmentObject var web: WebController
    @EnvironmentObject var ui: UIState
    @Environment(\.junoPalette) private var palette
    // Screenshots: -JunoNoticesDemoOpen thinker opens that pile.
    @State private var open: Set<NoticeSource> = Set((UserDefaults.standard.string(forKey: "JunoNoticesDemoOpen") ?? "")
        .split(separator: ",").compactMap { NoticeSource(rawValue: String($0)) })
    @State private var confirmClear = false

    private var piles: [(NoticeSource, [Notice])] {
        let groups = Dictionary(grouping: store.items, by: \.source)
        return groups.map { ($0.key, $0.value.sorted { $0.at > $1.at }) }
            .sorted { a, b in
                // Open problems and waiting questions first, then the newest pile.
                let ra = Self.rank(a.0, a.1), rb = Self.rank(b.0, b.1)
                return ra != rb ? ra < rb : (a.1.first?.at ?? .distantPast) > (b.1.first?.at ?? .distantPast)
            }
    }

    private static func rank(_ s: NoticeSource, _ list: [Notice]) -> Int {
        let live = list.contains { !$0.resolved }
        switch s {
        case .needs where live: return 0
        case .problem where live: return 1
        default: return 2
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            summary
            if !store.held.isEmpty { heldStrip }
            ForEach(piles, id: \.0) { source, list in
                NoticePile(source: source, list: list, open: Binding(
                    get: { open.contains(source) },
                    set: { v in if v { open.insert(source) } else { open.remove(source) } }),
                           act: act)
            }
            if !store.items.isEmpty { footer }
        }
        .onAppear { store.panelAppeared() }
        .onDisappear { store.panelDisappeared() }
    }

    // One sentence, built from the list itself (no model is called).
    private var summary: some View {
        let fresh = store.items.filter(store.isNew)
        return VStack(alignment: .leading, spacing: 4) {
            if let t = store.since {
                Text("Since you last looked · \(t.formatted(date: Calendar.current.isDateInToday(t) ? .omitted : .abbreviated, time: .shortened))")
                    .font(.system(size: 10.5)).foregroundStyle(Mono.muted)
            }
            Self.sentence(fresh, empty: store.items.isEmpty)
                .font(.system(size: 12)).foregroundStyle(Mono.text)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Self.box(palette).fill(Mono.raised))
        .accessibilityElement(children: .combine)
    }

    static func sentence(_ fresh: [Notice], empty: Bool) -> Text {
        if empty { return Text("Nothing yet. Finished work, questions, problems and filed reminders gather here.") }
        if fresh.isEmpty { return Text("Nothing new.") }
        func count(_ s: NoticeSource) -> Int { fresh.filter { $0.source == s }.count }
        var parts: [Text] = []
        func part(_ bold: String, _ rest: String) { parts.append(Text(bold).bold() + Text(rest)) }
        let th = count(.thinker), q = count(.needs), p = fresh.filter { $0.source == .problem && !$0.resolved }.count
        let f = count(.filed), r = count(.receipt)
        if th > 0 { part("\(th) task\(th == 1 ? "" : "s") finished", "") }
        if q > 0 { part("\(q) question\(q == 1 ? "" : "s")", q == 1 ? " waits for you" : " wait for you") }
        if let c = fresh.first(where: { $0.source == .checkin }) {
            part(c.title.contains("morning") ? "your morning brief" : "your evening wrap-up", " is ready")
        }
        if f > 0 { part("\(f) filing\(f == 1 ? "" : "s")", f == 1 ? " went through" : " went through") }
        if r > 0 { part("\(r) receipt\(r == 1 ? "" : "s")", "") }
        if p > 0 { part("\(p) problem\(p == 1 ? "" : "s")", p == 1 ? " needs a look" : " need a look") }
        guard !parts.isEmpty else { return Text("Nothing new.") }
        var out = parts[0]
        for (i, t) in parts.enumerated().dropFirst() { out = out + Text(i == parts.count - 1 ? " and " : ", ") + t }
        return out + Text(".")
    }

    private var heldStrip: some View {
        HStack(spacing: 6) {
            Image(systemName: "pause.circle").font(.system(size: 10.5))
            Text("\(store.held.count) held until this turn ends").font(.system(size: 11))
            Spacer(minLength: 0)
        }
        .foregroundStyle(Mono.muted)
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(Self.box(palette).strokeBorder(Mono.line, style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
        .accessibilityLabel("\(store.held.count) notifications held until this turn ends")
    }

    private var footer: some View {
        HStack {
            Text("Kept for 7 days").font(.system(size: 10)).foregroundStyle(Mono.faint)
            Spacer()
            Button(confirmClear ? "Clear \(store.items.count)?" : "Clear all") {
                if confirmClear { store.clearAll(); confirmClear = false } else {
                    confirmClear = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { confirmClear = false }
                }
            }
            .buttonStyle(NoticeButtonStyle(prominent: confirmClear))
            .help(confirmClear ? "Click again to clear every notification" : "Remove every notification (asks once)")
        }
    }

    /// Opens what the notification is about. Nothing is said out loud.
    func act(_ n: Notice) {
        switch n.action {
        case .talk: ui.tab = .talk
        case .calendar: ui.tab = .calendar
        case .journal: ui.tab = .journal
        case .model: Self.showPanel(.models)
        case .memory: Self.showPanel(.ram)
        case .voice: AppActions.openSettings(.voice)
        }
    }

    static func showPanel(_ id: PanelID) {
        let l = PanelLayout.shared
        if l.side(of: id) == nil { l.move(id, to: .right) }
        if l.isFolded(id) { l.toggleFold(id) }
        if l.side(of: id) == .left && !l.leftShown { l.toggleLeft() }
    }

    static func box(_ p: JunoPalette) -> some InsettableShape {
        RoundedRectangle(cornerRadius: p == .mono ? 8 : 2)
    }
}

/// One pile: closed, the newest item and a line naming the rest; open, every item.
struct NoticePile: View {
    let source: NoticeSource
    let list: [Notice]
    @Binding var open: Bool
    let act: (Notice) -> Void
    @ObservedObject private var store = NoticeStore.shared
    @EnvironmentObject var web: WebController
    @Environment(\.junoPalette) private var palette
    @State private var hover = false
    /// v0.18.1: swipe left on a pile (two fingers on a trackpad, or drag) to dismiss it, like the ×.
    @State private var swipe: CGFloat = 0
    @State private var swipeMonitor: Any?

    private var fresh: Int { list.filter(store.isNew).count }
    private var top: Notice { list[0] }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            if open && list.count > 1 {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(list) { n in row(n) }
                }
            } else {
                headline(top)
                if let d = top.detail, list.count == 1 || source == .problem || source == .needs {
                    Text(d).font(.system(size: 11)).foregroundStyle(Mono.muted).lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if list.count > 1 {
                    Text("+ " + list.dropFirst().prefix(3).map { $0.title }.joined(separator: " · "))
                        .font(.system(size: 10.5)).foregroundStyle(Mono.faint).lineLimit(1)
                }
            }
            actions
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(NoticesPanel.box(palette).fill(hover ? Mono.hover : Color.clear))
        .overlay(NoticesPanel.box(palette).strokeBorder(fresh > 0 && palette == .mono ? Mono.muted.opacity(0.6) : Mono.line))
        .overlay(alignment: .leading) {
            // Atomic: unread piles get the yellow edge bar instead of a dot.
            if palette == .atomic && fresh > 0 { Rectangle().fill(Mono.accent).frame(width: 3).padding(.vertical, 1) }
        }
        // Stacked look: one or two thin edges under a pile with more than one item.
        .background(alignment: .bottom) {
            if list.count > 1 && !open {
                NoticesPanel.box(palette).strokeBorder(Mono.line).frame(height: 10).padding(.horizontal, 6).offset(y: 4)
            }
        }
        .padding(.bottom, list.count > 1 && !open ? 4 : 0)
        .contentShape(Rectangle())
        .offset(x: swipe)
        .opacity(1 - min(0.6, Double(-swipe) / 220))
        .onHover { h in hover = h; h ? startSwipe() : stopSwipe() }
        .onDisappear { stopSwipe() }
        .onAppear { if UserDefaults.standard.string(forKey: "JunoNoticesDemoSwipe") == source.rawValue { swipe = -70 } }   // screenshots
        .gesture(DragGesture(minimumDistance: 14).onChanged { v in
            if abs(v.translation.width) > abs(v.translation.height) { swipe = min(0, v.translation.width) }
        }.onEnded { _ in endSwipe() })
        .onTapGesture { if list.count > 1 { withAnimation(.snappy(duration: 0.2)) { open.toggle() } } else { act(top) } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(source.title): \(list.count) notification\(list.count == 1 ? "" : "s"), \(fresh) new")
    }

    private func startSwipe() {
        guard swipeMonitor == nil else { return }
        var tracking = false
        swipeMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { e in
            guard e.hasPreciseScrollingDeltas else { return e }
            if e.momentumPhase != [] { return tracking ? nil : e }   // the glide after a swipe
            if e.phase == .began { tracking = abs(e.scrollingDeltaX) > abs(e.scrollingDeltaY) }
            guard tracking else { return e }   // vertical: the column scrolls as usual
            // Follow the fingers, whichever scrolling direction is set.
            let dx = e.isDirectionInvertedFromDevice ? e.scrollingDeltaX : -e.scrollingDeltaX
            if e.phase == .ended || e.phase == .cancelled { tracking = false; endSwipe() }
            else { swipe = min(0, swipe + dx) }
            return nil
        }
    }

    private func stopSwipe() {
        if let m = swipeMonitor { NSEvent.removeMonitor(m) }
        swipeMonitor = nil
        if swipe != 0 { endSwipe() }
    }

    private func endSwipe() {
        if swipe < -90 {
            withAnimation(.easeOut(duration: 0.18)) { swipe = -400 }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { store.dismiss(source); swipe = 0 }
        } else {
            withAnimation(.snappy(duration: 0.2)) { swipe = 0 }
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: source.symbol).font(.system(size: 10.5)).foregroundStyle(Mono.muted)
            Text((palette == .grid ? "> " : "") + source.title.uppercased())
                .font(.system(size: 9.5, weight: .semibold)).tracking(0.8)
                .foregroundStyle(palette == .grid ? Mono.accent : Mono.muted)
                .lineLimit(1).truncationMode(.tail).layoutPriority(-1)
            if list.count > 1 || fresh > 0 {
                Text(fresh > 0 && list.count > 1 ? (fresh == list.count ? "\(fresh) new" : "\(list.count) · \(fresh) new") : (fresh > 0 ? "new" : "\(list.count)"))
                    .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Mono.muted)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .overlay(Capsule().strokeBorder(Mono.line))
            }
            Spacer(minLength: 4)
            Text(Self.time(top.at)).font(.system(size: 10).monospacedDigit()).foregroundStyle(Mono.faint)
        }
    }

    private func headline(_ n: Notice) -> some View {
        let isNew = store.isNew(n)
        return HStack(alignment: .firstTextBaseline, spacing: 5) {
            if isNew && palette == .grid { Text("*").font(.system(size: 12, weight: .bold)).foregroundStyle(Mono.accent) }
            Text(n.title)
                .font(.system(size: 12, weight: isNew ? .semibold : .regular))
                .foregroundStyle(n.resolved ? Mono.muted : Mono.text)
                .strikethrough(false)
                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            if n.resolved { Text("resolved").font(.system(size: 10)).foregroundStyle(Mono.faint) }
        }
    }

    private func row(_ n: Notice) -> some View {
        let isNew = store.isNew(n)
        return Button { act(n) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Group {
                    if palette == .grid { Text(isNew ? "*" : " ").font(.system(size: 11, weight: .bold)).foregroundStyle(Mono.accent) }
                    else { Circle().fill(isNew && palette == .mono ? Mono.text : Color.clear).frame(width: 4, height: 4) }
                }
                .frame(width: 6)
                Image(systemName: n.symbol ?? source.symbol).font(.system(size: 10.5)).foregroundStyle(Mono.muted)
                VStack(alignment: .leading, spacing: 1) {
                    Text(n.title).font(.system(size: 11.5, weight: isNew ? .semibold : .regular))
                        .foregroundStyle(n.resolved ? Mono.muted : Mono.text).lineLimit(2)
                    if let d = n.detail { Text(d).font(.system(size: 10.5)).foregroundStyle(Mono.muted).lineLimit(1) }
                }
                Spacer(minLength: 4)
                Text(Self.time(n.at)).font(.system(size: 10).monospacedDigit()).foregroundStyle(Mono.faint)
            }
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .top) { Rectangle().fill(Mono.line).frame(height: 1).opacity(n.id == list.first?.id ? 0 : 1) }
        .help(Self.actionLabel(n))
    }

    private var actions: some View {
        HStack(spacing: 6) {
            Button(Self.actionLabel(top)) { act(top) }
                .buttonStyle(NoticeButtonStyle(prominent: source == .thinker || source == .needs))
            if source == .filed, top.undo, web.canUndo || store.demoFrozen {
                Button("Undo") { web.undoFiling() }
                    .buttonStyle(NoticeButtonStyle(prominent: false))
                    .help("Remove what was just filed (while \(AssistantName.current) still can)")
            }
            Spacer(minLength: 0)
            if list.count > 1 {
                Button { withAnimation(.snappy(duration: 0.2)) { open.toggle() } } label: {
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(Mono.muted)
                        .rotationEffect(.degrees(open ? 180 : 0))
                        .frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(open ? "Close the pile" : "Open the pile (\(list.count))")
                .accessibilityLabel(open ? "Close the \(source.title) pile" : "Open the \(source.title) pile")
            }
            Button { withAnimation(.snappy(duration: 0.2)) { store.dismiss(source) } } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(Mono.muted)
                    .frame(width: 18, height: 18).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(hover ? 1 : 0.35)
            .help("Dismiss this pile (or swipe it left)")
            .accessibilityLabel("Dismiss the \(source.title) pile")
        }
    }

    static func actionLabel(_ n: Notice) -> String {
        switch n.action {
        case .talk: return n.source == .needs ? "Answer in Talk" : "Continue in Talk"
        case .calendar: return "Open Calendar"
        case .journal: return "Open Journal"
        case .model: return "Open Model panel"
        case .memory: return "Open Memory"
        case .voice: return "Voice settings"
        }
    }

    static func time(_ d: Date) -> String {
        Calendar.current.isDateInToday(d) ? d.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute())
            : d.formatted(.dateTime.weekday(.abbreviated).hour(.twoDigits(amPM: .omitted)).minute())
    }
}

/// Small buttons in the panel: Mono a capsule, Atomic and Grid bracketed like the rest of those themes.
struct NoticeButtonStyle: ButtonStyle {
    let prominent: Bool
    @Environment(\.junoPalette) private var palette
    func makeBody(configuration: Configuration) -> some View {
        let label = configuration.label.font(.system(size: 10.5, weight: .medium)).lineLimit(1)
        return Group {
            switch palette {
            case .grid:
                HStack(spacing: 0) { Text("["); label; Text("]") }
                    .foregroundStyle(prominent ? Mono.accent : Mono.muted)
                    .padding(.horizontal, 4).padding(.vertical, 2)
                    .overlay(Rectangle().strokeBorder(prominent ? Mono.accent.opacity(0.6) : Mono.line))
            case .atomic:
                label.foregroundStyle(prominent ? Mono.accentInk : Mono.text)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Rectangle().fill(prominent ? Mono.accent : Color.clear))
                    .overlay(Rectangle().strokeBorder(prominent ? Mono.accent : Mono.frame))
            case .mono:
                label.foregroundStyle(prominent ? Mono.bg : Mono.text)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(prominent ? Mono.text : Color.clear))
                    .overlay(Capsule().strokeBorder(prominent ? Mono.text : Mono.line))
            }
        }
        .opacity(configuration.isPressed ? 0.7 : 1)
        .fixedSize()
    }
}

// MARK: - The serious card in Talk

/// During a conversation, a serious problem shows here at once: small, at the top of Talk, hidden with one click.
/// Settings › General can hide these cards while talking entirely (they still go to the panel).
struct SeriousTalkCard: View {
    @ObservedObject private var store = NoticeStore.shared
    @EnvironmentObject var web: WebController
    @AppStorage(NoticeStore.hideSeriousKey) private var hideAll = false
    @Environment(\.junoPalette) private var palette

    var body: some View {
        if web.live || store.busy, !hideAll, let n = store.talkCard {
            HStack(spacing: 8) {
                Image(systemName: n.symbol ?? "exclamationmark.triangle").font(.system(size: 11, weight: .semibold))
                VStack(alignment: .leading, spacing: 1) {
                    Text(n.title).font(.system(size: 11.5, weight: .semibold)).lineLimit(1)
                    if let d = n.detail { Text(d).font(.system(size: 10.5)).foregroundStyle(Mono.muted).lineLimit(1) }
                }
                Button(NoticePile.actionLabel(n)) { open(n) }.buttonStyle(NoticeButtonStyle(prominent: false))
                Button { withAnimation(.snappy(duration: 0.2)) { _ = store.hiddenCards.insert(n.id) } } label: {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Mono.muted)
                        .frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Hide (it stays in Notifications)")
                .accessibilityLabel("Hide this problem card")
            }
            .foregroundStyle(Mono.text)
            .padding(.leading, 10).padding(.trailing, 6).padding(.vertical, 6)
            .frame(maxWidth: 420, alignment: .leading)
            .background(NoticesPanel.box(palette).fill(Mono.surface))
            .overlay(NoticesPanel.box(palette).strokeBorder(palette == .mono ? Mono.muted.opacity(0.5) : Mono.frame))
            .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
            .padding(.bottom, 60)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Problem: \(n.title)")
        }
    }

    private func open(_ n: Notice) {
        switch n.action {
        case .model: NoticesPanel.showPanel(.models)
        case .memory: NoticesPanel.showPanel(.ram)
        case .voice: AppActions.openSettings(.voice)
        default: break
        }
        _ = store.hiddenCards.insert(n.id)
    }
}
