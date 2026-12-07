import AppKit
import EventKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Model

/// One thing on a day: a calendar event or a reminder.
struct CalItem: Identifiable, Hashable {
    enum Kind: Hashable { case event, reminder }
    let id: String            // EventKit identifier (eventIdentifier / calendarItemIdentifier)
    let kind: Kind
    var title: String
    var start: Date?          // the event start or the reminder due date
    var end: Date?
    var hasTime: Bool         // false: all-day event or a reminder with a date but no time
    var done: Bool
    var source: String        // calendar or list name
    var sourceID: String
    var notes: String = ""

    var overdue: Bool {
        guard kind == .reminder, !done, let s = start else { return false }
        return hasTime ? s < Date() : s < Calendar.current.startOfDay(for: Date())
    }
}

/// Morning / afternoon / evening / anytime, with owner-set boundaries (Settings).
enum DayPart: String, CaseIterable, Identifiable {
    case morning, afternoon, evening, anytime
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    /// The time an item gets when it is dragged into this part.
    func defaultHour(_ b: CalendarPrefs) -> Int? {
        switch self {
        case .morning: return min(9, b.morningEnd - 1)
        case .afternoon: return max(b.morningEnd, min(14, b.afternoonEnd - 1))
        case .evening: return max(b.afternoonEnd, 19)
        case .anytime: return nil
        }
    }
}

/// Calendar settings: hidden calendars and lists (new ones are shown by default) and the day-part boundaries.
final class CalendarPrefs: ObservableObject {
    static let shared = CalendarPrefs()
    @AppStorage("junoCal.morningEnd") var morningEnd = 12
    @AppStorage("junoCal.afternoonEnd") var afternoonEnd = 17
    @Published var hiddenCalendars: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "junoCal.hiddenCalendars") ?? []) {
        didSet { UserDefaults.standard.set(Array(hiddenCalendars), forKey: "junoCal.hiddenCalendars") }
    }
    @Published var hiddenLists: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "junoCal.hiddenLists") ?? []) {
        didSet { UserDefaults.standard.set(Array(hiddenLists), forKey: "junoCal.hiddenLists") }
    }
    func part(of item: CalItem) -> DayPart {
        guard item.hasTime, let s = item.start else { return .anytime }
        let h = Calendar.current.component(.hour, from: s)
        return h < morningEnd ? .morning : (h < afternoonEnd ? .afternoon : .evening)
    }
}

/// Live, two-way EventKit data for the Calendar area. Reads happen off the main thread; EventKit's change
/// notification (iPhone, Reminders, Calendar or Juno itself) reloads the visible range, debounced.
@MainActor
final class CalendarStore: ObservableObject {
    static let shared = CalendarStore()
    nonisolated(unsafe) let ek = EKEventStore()

    @Published private(set) var byDay: [Date: [CalItem]] = [:]      // start of day -> items
    @Published private(set) var undated: [CalItem] = []              // open reminders without a date (Lists view)
    @Published private(set) var completed: [CalItem] = []            // recently completed reminders (Lists view: Done)
    @Published private(set) var eventCalendars: [(id: String, title: String)] = []
    @Published private(set) var reminderLists: [(id: String, title: String)] = []
    @Published private(set) var lastError: String?
    @Published private(set) var loadedRange: ClosedRange<Date>?
    private var range: (Date, Date)?
    private var observer: Any?
    private var pending: DispatchWorkItem?
    private var generation = 0

    /// Screenshots and UI checks (-JunoDemo): sample items, no EventKit access and no permission dialogs.
    private var demo: Bool { UserDefaults.standard.string(forKey: "JunoDemo") != nil }

    func start() {
        guard observer == nil, !demo else { return }
        observer = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: ek, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.scheduleReload() }
        }
        Task {
            _ = try? await ek.requestFullAccessToEvents()
            _ = try? await ek.requestFullAccessToReminders()
            reload()
        }
    }

    func show(from: Date, to: Date) {
        if let r = range, r.0 <= from, r.1 >= to { return }
        range = (from, to)
        reload()
    }

    private func scheduleReload() {
        pending?.cancel()
        let w = DispatchWorkItem { [weak self] in Task { @MainActor in self?.reload() } }
        pending = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: w)
    }

    func reload() {
        guard let (from, to) = range else { return }
        if demo { loadDemo(from, to); return }
        generation += 1
        let gen = generation
        let prefs = CalendarPrefs.shared
        let hiddenC = prefs.hiddenCalendars, hiddenL = prefs.hiddenLists
        let ek = self.ek
        DispatchQueue.global(qos: .userInitiated).async {
            let cal = Calendar.current
            let evCals = ek.calendars(for: .event)
            let remLists = ek.calendars(for: .reminder)
            let shownEv = evCals.filter { !hiddenC.contains($0.calendarIdentifier) }
            let shownRem = remLists.filter { !hiddenL.contains($0.calendarIdentifier) }
            var items: [CalItem] = []
            if !shownEv.isEmpty {
                let pred = ek.predicateForEvents(withStart: from, end: to, calendars: shownEv)
                for e in ek.events(matching: pred) {
                    items.append(CalItem(id: e.eventIdentifier ?? e.calendarItemIdentifier, kind: .event, title: e.title ?? "Untitled",
                                         start: e.startDate, end: e.endDate, hasTime: !e.isAllDay, done: false,
                                         source: e.calendar.title, sourceID: e.calendar.calendarIdentifier, notes: e.notes ?? ""))
                }
            }
            func rem(_ r: EKReminder) -> CalItem {
                let dc = r.dueDateComponents
                let date = dc.flatMap { cal.date(from: $0) }
                return CalItem(id: r.calendarItemIdentifier, kind: .reminder, title: r.title ?? "Untitled", start: date, end: nil,
                               hasTime: dc?.hour != nil, done: r.isCompleted, source: r.calendar.title,
                               sourceID: r.calendar.calendarIdentifier, notes: r.notes ?? "")
            }
            let group = DispatchGroup()
            var open: [EKReminder] = [], done: [EKReminder] = []
            if !shownRem.isEmpty {
                group.enter()
                ek.fetchReminders(matching: ek.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: shownRem)) {
                    open = $0 ?? []; group.leave()
                }
                group.enter()
                let since = cal.date(byAdding: .day, value: -45, to: from) ?? from
                ek.fetchReminders(matching: ek.predicateForCompletedReminders(withCompletionDateStarting: since, ending: to, calendars: shownRem)) {
                    done = $0 ?? []; group.leave()
                }
            }
            group.wait()
            let openItems = open.map(rem), doneItems = done.map(rem)
            // Open reminders: in range by due date, plus everything overdue (shown on its due day); done ones by due day.
            for r in openItems where r.start != nil { items.append(r) }
            for r in doneItems where r.start.map({ $0 >= from && $0 <= to }) ?? false { items.append(r) }
            var map: [Date: [CalItem]] = [:]
            for i in items {
                guard let s = i.start else { continue }
                map[cal.startOfDay(for: s), default: []].append(i)
            }
            for k in map.keys {
                map[k]!.sort { a, b in
                    if a.hasTime != b.hasTime { return a.hasTime }
                    return (a.start ?? .distantPast) < (b.start ?? .distantPast)
                }
            }
            let undated = openItems.filter { $0.start == nil }.sorted { $0.title < $1.title }
            let completed = doneItems.sorted { ($0.start ?? .distantPast) > ($1.start ?? .distantPast) }
            let evList = evCals.map { (id: $0.calendarIdentifier, title: $0.title) }.sorted { $0.title < $1.title }
            let remList = remLists.map { (id: $0.calendarIdentifier, title: $0.title) }.sorted { $0.title < $1.title }
            DispatchQueue.main.async {
                guard gen == self.generation else { return }
                self.byDay = map
                self.undated = undated
                self.completed = completed
                self.eventCalendars = evList
                self.reminderLists = remList
                self.loadedRange = from...to
            }
        }
    }

    private func loadDemo(_ from: Date, _ to: Date) {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        func at(_ day: Int, _ hour: Int?) -> Date {
            let d = cal.date(byAdding: .day, value: day, to: today)!
            return hour.map { cal.date(bySettingHour: $0, minute: 30, second: 0, of: d)! } ?? d
        }
        let samples: [CalItem] = [
            CalItem(id: "demo-1", kind: .event, title: "Team stand-up", start: at(0, 9), end: at(0, 10), hasTime: true, done: false, source: "Work", sourceID: "w"),
            CalItem(id: "demo-2", kind: .reminder, title: "Send the brief", start: at(0, 14), end: nil, hasTime: true, done: false, source: "Reminders", sourceID: "r"),
            CalItem(id: "demo-3", kind: .reminder, title: "Book the venue", start: at(-2, nil), end: nil, hasTime: false, done: false, source: "Reminders", sourceID: "r"),
            CalItem(id: "demo-4", kind: .event, title: "Dinner", start: at(0, 19), end: at(0, 21), hasTime: true, done: false, source: "Home", sourceID: "h"),
            CalItem(id: "demo-5", kind: .event, title: "Holiday", start: at(1, nil), end: at(2, nil), hasTime: false, done: false, source: "Home", sourceID: "h"),
            CalItem(id: "demo-6", kind: .reminder, title: "Pay the rent", start: at(3, nil), end: nil, hasTime: false, done: true, source: "Reminders", sourceID: "r"),
        ]
        var map: [Date: [CalItem]] = [:]
        for i in samples { if let s = i.start { map[cal.startOfDay(for: s), default: []].append(i) } }
        byDay = map
        undated = [CalItem(id: "demo-7", kind: .reminder, title: "Read the contract", start: nil, end: nil, hasTime: false, done: false, source: "Reminders", sourceID: "r")]
        completed = samples.filter(\.done)
        eventCalendars = [("w", "Work"), ("h", "Home")]
        reminderLists = [("r", "Reminders")]
        loadedRange = from...to
    }

    func items(on day: Date) -> [CalItem] { byDay[Calendar.current.startOfDay(for: day)] ?? [] }
    var allOpenDated: [CalItem] { byDay.values.flatMap { $0 }.filter { $0.kind == .reminder && !$0.done } }

    // MARK: writes (EventKit saves; the change notification refreshes every view)

    func toggle(_ item: CalItem) {
        guard item.kind == .reminder, let r = ek.calendarItem(withIdentifier: item.id) as? EKReminder else { return }
        r.isCompleted.toggle()
        save { try self.ek.save(r, commit: true) }
    }

    /// Move to another day and/or day part. Events keep their length; a time is set only when the part changes.
    func move(_ item: CalItem, to day: Date, part: DayPart?) {
        let cal = Calendar.current
        let prefs = CalendarPrefs.shared
        let keepPart = part == nil || part == prefs.part(of: item)
        func target(_ old: Date?) -> (Date, Bool) {
            var dc = cal.dateComponents([.year, .month, .day], from: day)
            if keepPart, let old, item.hasTime {
                let t = cal.dateComponents([.hour, .minute], from: old)
                dc.hour = t.hour; dc.minute = t.minute
                return (cal.date(from: dc)!, true)
            }
            let p = part ?? (item.hasTime ? prefs.part(of: item) : .anytime)
            if let h = p.defaultHour(prefs) {
                dc.hour = h; dc.minute = 0
                return (cal.date(from: dc)!, true)
            }
            return (cal.date(from: dc)!, false)
        }
        switch item.kind {
        case .reminder:
            guard let r = ek.calendarItem(withIdentifier: item.id) as? EKReminder else { return }
            let (d, timed) = target(item.start)
            r.dueDateComponents = cal.dateComponents(timed ? [.year, .month, .day, .hour, .minute] : [.year, .month, .day], from: d)
            save { try self.ek.save(r, commit: true) }
        case .event:
            guard let e = ek.event(withIdentifier: item.id) else { return }
            let length = e.endDate.timeIntervalSince(e.startDate)
            let (d, timed) = target(e.startDate)
            if !timed && !e.isAllDay { e.isAllDay = true }
            e.startDate = d
            e.endDate = d.addingTimeInterval(e.isAllDay ? max(length, 86_399) : length)
            save { try self.ek.save(e, span: .thisEvent, commit: true) }
        }
    }

    /// Quick add for a day: "dentist 3pm", "call mum", "lunch with Sam at 1 for an hour" (an event when it says
    /// "meeting/lunch/dinner/call with … at" and has a time; otherwise a reminder in the list that fits).
    func quickAdd(_ text: String, on day: Date) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        let cal = Calendar.current
        var title = t, when: Date?, timed = false
        if let det = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue),
           let m = det.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)), let d = m.date {
            let r = Range(m.range, in: t)!
            title = t.replacingCharacters(in: r, with: "").trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            let saysDay = t[r].range(of: #"(today|tomorrow|mon|tue|wed|thu|fri|sat|sun|\d{1,2}[/.]\d{1,2}|jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)"#,
                                     options: [.regularExpression, .caseInsensitive]) != nil
            var dc = cal.dateComponents([.year, .month, .day], from: saysDay ? d : day)
            let tc = cal.dateComponents([.hour, .minute], from: d)
            timed = t[r].range(of: #"(\d\s*(am|pm)|\d:\d\d|noon|midday|morning|evening|night|afternoon)"#, options: [.regularExpression, .caseInsensitive]) != nil
            if timed { dc.hour = tc.hour; dc.minute = tc.minute }
            when = cal.date(from: dc)
        }
        if title.isEmpty { title = t }
        let start = when ?? cal.startOfDay(for: day)
        let isEvent = timed && t.range(of: #"\b(meeting|lunch|dinner|breakfast|coffee|appointment|class|call with|catch up)\b"#,
                                       options: [.regularExpression, .caseInsensitive]) != nil
        if isEvent, let c = ek.defaultCalendarForNewEvents {
            let e = EKEvent(eventStore: ek)
            e.title = title.prefix(1).uppercased() + title.dropFirst()
            e.startDate = start
            e.endDate = start.addingTimeInterval(t.range(of: "hour", options: .caseInsensitive) != nil ? 3600 : 1800)
            e.calendar = c
            save { try self.ek.save(e, span: .thisEvent, commit: true) }
        } else {
            let r = EKReminder(eventStore: ek)
            r.title = title.prefix(1).uppercased() + title.dropFirst()
            r.calendar = list(for: title) ?? ek.defaultCalendarForNewReminders()
            r.dueDateComponents = cal.dateComponents(timed ? [.year, .month, .day, .hour, .minute] : [.year, .month, .day], from: start)
            save { try self.ek.save(r, commit: true) }
        }
    }

    /// The list that fits, the way Juno files: a list named for the life area, else the default list.
    private func list(for title: String) -> EKCalendar? {
        let area = LifeArea.guess(title)
        let words: [LifeArea: [String]] = [.work: ["work", "freelance", "job"], .family: ["family"], .health: ["health"],
                                           .finance: ["finance", "money", "bills"], .learning: ["learning", "study", "course"],
                                           .personal: ["personal", "errands"], .friends: ["friends", "social"]]
        let lists = ek.calendars(for: .reminder).filter { $0.allowsContentModifications }
        return lists.first { l in (words[area] ?? []).contains { l.title.lowercased().contains($0) } }
    }

    /// Adds an undated reminder to a chosen list (Lists view).
    func addUndated(_ text: String, listID: String?) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        let r = EKReminder(eventStore: ek)
        r.title = t
        r.calendar = listID.flatMap { ek.calendar(withIdentifier: $0) } ?? list(for: t) ?? ek.defaultCalendarForNewReminders()
        save { try self.ek.save(r, commit: true) }
    }

    private func save(_ f: () throws -> Void) {
        do { try f(); lastError = nil } catch { lastError = error.localizedDescription }
    }
}

// MARK: - The Calendar area

struct CalendarView: View {
    @StateObject private var store = CalendarStore.shared
    @ObservedObject private var prefs = CalendarPrefs.shared
    @State private var selected = Calendar.current.startOfDay(for: Date())
    @State private var month = Calendar.current.dateInterval(of: .month, for: Date())!.start
    @AppStorage("junoCal.listsMode") private var listsMode = false
    @State private var showSettings = false
    @State private var drawer: Drawer?
    @State private var newFocus = false
    @FocusState private var focused: Bool
    enum Drawer: Identifiable { case chat, vault; var id: Int { self == .chat ? 0 : 1 } }

    private let cal = Calendar.current

    var body: some View {
        HStack(spacing: 0) {
            DayColumn(day: $selected, drawer: $drawer, newFocus: $newFocus)
                .frame(width: 300)
                .background(Mono.surface)
                .overlay(alignment: .trailing) { Rectangle().fill(Mono.line).frame(width: 1) }
            VStack(spacing: 0) {
                toolbar
                if listsMode { ListsView() } else { MonthGrid(month: month, selected: $selected) }
            }
            .overlay(alignment: .leading) {
                if let d = drawer {
                    DayDrawer(kind: d, day: selected) { withAnimation(.snappy) { drawer = nil } }
                        .frame(width: 320)
                        .transition(.move(edge: .leading).combined(with: .opacity))
                }
            }
        }
        .foregroundStyle(Mono.text)
        .background(Mono.bg)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) { step(-1); return .handled }
        .onKeyPress(.rightArrow) { step(1); return .handled }
        .onKeyPress(.upArrow) { step(-7); return .handled }
        .onKeyPress(.downArrow) { step(7); return .handled }
        .onKeyPress(characters: .init(charactersIn: "tT")) { _ in today(); return .handled }
        .onKeyPress(characters: .init(charactersIn: "nN")) { _ in newFocus = true; return .handled }
        .onAppear {
            store.start()
            load()
            focused = true
            if let d = UserDefaults.standard.string(forKey: "JunoCalendarDemoDay"), let dd = ISO8601DateFormatter().date(from: d + "T12:00:00Z") {
                selected = cal.startOfDay(for: dd)
                month = cal.dateInterval(of: .month, for: dd)!.start
            }
        }
        .onChange(of: month) { _, _ in load() }
        .onChange(of: selected) { _, d in
            let m = cal.dateInterval(of: .month, for: d)!.start
            if m != month { month = m }
        }
        .onChange(of: prefs.hiddenCalendars) { _, _ in store.reload() }
        .onChange(of: prefs.hiddenLists) { _, _ in store.reload() }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            MonoIconButton(symbol: "chevron.left", help: "Previous month") { month = cal.date(byAdding: .month, value: -1, to: month)! }
            Button("Today") { today() }.buttonStyle(.plain)
                .padding(.horizontal, 10).frame(height: 26)
                .background(Capsule().fill(Mono.raised)).overlay(Capsule().strokeBorder(Mono.line))
                .help("Today (T)")
            MonoIconButton(symbol: "chevron.right", help: "Next month") { month = cal.date(byAdding: .month, value: 1, to: month)! }
            Text(month.formatted(.dateTime.month(.wide).year())).font(.system(size: 15, weight: .semibold)).padding(.leading, 6)
            Spacer()
            Picker("", selection: $listsMode) { Text("Month").tag(false); Text("Lists").tag(true) }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            MonoIconButton(symbol: "plus", help: "New (N)") { newFocus = true }
            MonoIconButton(symbol: "gearshape", help: "Calendar settings") { showSettings.toggle() }
                .popover(isPresented: $showSettings, arrowEdge: .bottom) { CalendarSettings().frame(width: 280).padding(14) }
        }
        .padding(.horizontal, 14).padding(.top, 44).padding(.bottom, 10)
        .overlay(alignment: .bottom) { Rectangle().fill(Mono.line).frame(height: 1) }
    }

    private func step(_ days: Int) { selected = cal.date(byAdding: .day, value: days, to: selected)! }
    private func today() {
        selected = cal.startOfDay(for: Date())
        month = cal.dateInterval(of: .month, for: Date())!.start
    }
    private func load() {
        // The whole month grid (6 weeks) plus the week strip around the selected day.
        let gridStart = cal.date(byAdding: .day, value: -((cal.component(.weekday, from: month) + 5) % 7) - 7, to: month)!
        store.show(from: gridStart, to: cal.date(byAdding: .day, value: 56, to: gridStart)!)
    }
}

/// Monday of the week that holds `d`.
private func monday(_ d: Date) -> Date {
    let cal = Calendar.current
    let wd = (cal.component(.weekday, from: d) + 5) % 7
    return cal.date(byAdding: .day, value: -wd, to: cal.startOfDay(for: d))!
}

// MARK: Left column: week strip + the selected day

struct DayColumn: View {
    @Binding var day: Date
    @Binding var drawer: CalendarView.Drawer?
    @Binding var newFocus: Bool
    @ObservedObject private var store = CalendarStore.shared
    @ObservedObject private var prefs = CalendarPrefs.shared
    @State private var quick = ""
    @FocusState private var quickFocused: Bool
    private let cal = Calendar.current

    var body: some View {
        let items = store.items(on: day)
        VStack(alignment: .leading, spacing: 0) {
            weekStrip.padding(.top, 44)
            Rectangle().fill(Mono.line).frame(height: 1)
            HStack(alignment: .firstTextBaseline) {
                Text(day.formatted(.dateTime.weekday(.wide).day().month(.wide))).font(.system(size: 14, weight: .semibold))
                Spacer()
                let ev = items.filter { $0.kind == .event }.count, rm = items.count - ev
                Text("\(ev) event\(ev == 1 ? "" : "s") · \(rm) reminder\(rm == 1 ? "" : "s")").font(.caption).foregroundStyle(Mono.muted)
            }
            .padding(.horizontal, 14).padding(.top, 12)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(DayPart.allCases) { p in
                        let list = items.filter { prefs.part(of: $0) == p }
                        if !list.isEmpty || p != .anytime {
                            PartSection(part: p, items: list, day: day)
                        }
                    }
                    TextField("+ Add for this day", text: $quick)
                        .textFieldStyle(.plain).font(.system(size: 12))
                        .focused($quickFocused)
                        .onSubmit { store.quickAdd(quick, on: day); quick = "" }
                        .padding(.horizontal, 10).padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 8).strokeBorder(Mono.line, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                        .padding(.top, 12)
                        .help("Type naturally: \"dentist 3pm\", \"lunch with Sam at 1\". Return adds it; Juno picks the list.")
                    if let e = store.lastError { Text(e).font(.caption).foregroundStyle(Mono.muted).padding(.top, 6) }
                }
                .padding(.horizontal, 14).padding(.bottom, 12)
            }
            Rectangle().fill(Mono.line).frame(height: 1)
            HStack(spacing: 8) {
                footButton("Chat that day", "bubble.left.and.bubble.right") { drawer = drawer == .chat ? nil : .chat }
                footButton("Open in vault", "folder") { drawer = drawer == .vault ? nil : .vault }
            }
            .padding(12)
        }
        .onChange(of: newFocus) { _, f in if f { quickFocused = true; newFocus = false } }
    }

    private var weekStrip: some View {
        let start = monday(day)
        return VStack(spacing: 4) {
            HStack {
                Button { day = cal.date(byAdding: .day, value: -7, to: day)! } label: { Image(systemName: "chevron.left") }
                    .buttonStyle(.plain).help("Previous week")
                Spacer()
                Text("Week of \(start.formatted(.dateTime.day().month(.abbreviated)))").font(.caption).foregroundStyle(Mono.muted)
                Spacer()
                Button { day = cal.date(byAdding: .day, value: 7, to: day)! } label: { Image(systemName: "chevron.right") }
                    .buttonStyle(.plain).help("Next week")
            }
            .foregroundStyle(Mono.muted)
            .padding(.horizontal, 14)
            HStack(spacing: 3) {
                ForEach(0..<7, id: \.self) { i in
                    let d = cal.date(byAdding: .day, value: i, to: start)!
                    StripDay(date: d, selected: cal.isDate(d, inSameDayAs: day), count: store.items(on: d).count) { day = d }
                }
            }
            .padding(.horizontal, 10).padding(.bottom, 10)
        }
    }

    private func footButton(_ title: String, _ symbol: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol).font(.system(size: 11.5)).frame(maxWidth: .infinity).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8).strokeBorder(Mono.line))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct StripDay: View {
    let date: Date
    let selected: Bool
    let count: Int
    let action: () -> Void
    @ObservedObject private var store = CalendarStore.shared
    @State private var dropping = false
    var body: some View {
        let today = Calendar.current.isDateInToday(date)
        Button(action: action) {
            VStack(spacing: 3) {
                Text(date.formatted(.dateTime.weekday(.narrow))).font(.system(size: 10))
                Text(date.formatted(.dateTime.day())).font(.system(size: 14, weight: .semibold))
                    .underline(today && !selected)
                HStack(spacing: 2) {
                    ForEach(0..<min(count, 3), id: \.self) { _ in Circle().frame(width: 4, height: 4) }
                }
                .frame(height: 4)
            }
            .foregroundStyle(selected ? Mono.bg : Mono.text)
            .frame(maxWidth: .infinity).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 9).fill(selected ? Mono.text : (dropping ? Mono.hover : .clear)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(date.formatted(date: .complete, time: .omitted)), \(count) items")
        .dropDestination(for: String.self) { ids, _ in
            ids.forEach { id in if let it = findItem(id) { store.move(it, to: date, part: nil) } }
            return true
        } isTargeted: { dropping = $0 }
    }
}

@MainActor private func findItem(_ id: String) -> CalItem? {
    CalendarStore.shared.byDay.values.lazy.flatMap { $0 }.first { $0.id == id }
}

struct PartSection: View {
    let part: DayPart
    let items: [CalItem]
    let day: Date
    @ObservedObject private var store = CalendarStore.shared
    @State private var dropping = false
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(part.title.uppercased()).font(.system(size: 10.5, weight: .semibold)).tracking(0.6).foregroundStyle(Mono.muted)
                Rectangle().fill(Mono.line).frame(height: 1)
            }
            .padding(.top, 12).padding(.bottom, 2)
            if items.isEmpty {
                Text(" ").font(.caption).frame(height: 14)
            }
            ForEach(items) { ItemRow(item: $0) }
        }
        .padding(.horizontal, 4)
        .background(RoundedRectangle(cornerRadius: 8).fill(dropping ? Mono.hover : .clear))
        .dropDestination(for: String.self) { ids, _ in
            ids.forEach { id in if let it = findItem(id) { store.move(it, to: day, part: part) } }
            return true
        } isTargeted: { dropping = $0 }
    }
}

struct ItemRow: View {
    let item: CalItem
    @ObservedObject private var store = CalendarStore.shared
    var body: some View {
        HStack(spacing: 8) {
            Text(item.hasTime ? (item.start?.formatted(date: .omitted, time: .shortened) ?? "") : (item.kind == .event ? "all day" : ""))
                .font(.system(size: 10.5).monospacedDigit()).foregroundStyle(Mono.muted).frame(width: 52, alignment: .leading)
            if item.kind == .event {
                RoundedRectangle(cornerRadius: 2).fill(Mono.text).frame(width: 3, height: 15).padding(.horizontal, 4.5)
            } else {
                Button { store.toggle(item) } label: {
                    Circle().strokeBorder(item.done ? Mono.faint : Mono.text, lineWidth: 1.5)
                        .background(Circle().fill(item.done ? Mono.faint : .clear))
                        .frame(width: 12, height: 12)
                }
                .buttonStyle(.plain)
                .help(item.done ? "Mark as not done" : "Complete (also in Reminders)")
            }
            Text((item.overdue ? "! " : "") + item.title)
                .font(.system(size: 12.5, weight: item.overdue ? .bold : .regular))
                .strikethrough(item.done)
                .foregroundStyle(item.done ? Mono.faint : Mono.text)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(item.source).font(.system(size: 10)).foregroundStyle(Mono.muted).lineLimit(1)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .draggable(item.id) {
            Text(item.title).font(.caption).padding(6).background(RoundedRectangle(cornerRadius: 6).fill(Mono.raised))
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: Right: month grid

struct MonthGrid: View {
    let month: Date
    @Binding var selected: Date
    @ObservedObject private var store = CalendarStore.shared
    private let cal = Calendar.current

    var body: some View {
        let start = monday(month)
        let weeks = 6
        let selWeek = monday(selected)
        GeometryReader { g in
            let cellH = max(60, (g.size.height - 24) / CGFloat(weeks))
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    ForEach(["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"], id: \.self) {
                        Text($0).font(.system(size: 10.5)).foregroundStyle(Mono.muted).frame(maxWidth: .infinity).frame(height: 24)
                    }
                }
                ForEach(0..<weeks, id: \.self) { w in
                    HStack(spacing: 0) {
                        ForEach(0..<7, id: \.self) { i in
                            let d = cal.date(byAdding: .day, value: w * 7 + i, to: start)!
                            MonthCell(date: d, inMonth: cal.isDate(d, equalTo: month, toGranularity: .month),
                                      selected: cal.isDate(d, inSameDayAs: selected),
                                      inSelectedWeek: cal.isDate(monday(d), inSameDayAs: selWeek),
                                      items: store.items(on: d)) { selected = d }
                                .frame(maxWidth: .infinity).frame(height: cellH)
                        }
                    }
                }
            }
        }
    }
}

struct MonthCell: View {
    let date: Date
    let inMonth: Bool
    let selected: Bool
    let inSelectedWeek: Bool
    let items: [CalItem]
    let action: () -> Void
    @ObservedObject private var store = CalendarStore.shared
    @State private var dropping = false
    var body: some View {
        let today = Calendar.current.isDateInToday(date)
        VStack(alignment: .leading, spacing: 2) {
            Text(date.formatted(.dateTime.day()))
                .font(.system(size: 10.5, weight: today ? .semibold : .regular))
                .foregroundStyle(today ? Mono.bg : Mono.muted)
                .padding(.horizontal, today ? 5 : 0)
                .background(Capsule().fill(today ? Mono.text : .clear))
            ForEach(items.prefix(3)) { it in
                if it.kind == .event {
                    Text(it.title).font(.system(size: 10)).lineLimit(1)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 3).fill(selected ? Mono.bg : Mono.raised))
                        .overlay(alignment: .leading) { Rectangle().fill(Mono.text).frame(width: 2) }
                } else {
                    HStack(spacing: 3) {
                        Circle().strokeBorder(Mono.text, lineWidth: 1.2).frame(width: 7, height: 7)
                        Text(it.title).font(.system(size: 10, weight: it.overdue ? .bold : .regular)).strikethrough(it.done).lineLimit(1)
                    }
                    .foregroundStyle(it.done ? Mono.faint : Mono.text)
                }
            }
            if items.count > 3 {
                Text("+\(items.count - 3) more").font(.system(size: 9.5)).foregroundStyle(Mono.muted)
            }
            Spacer(minLength: 0)
        }
        .padding(4)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .opacity(inMonth ? 1 : 0.45)
        .background(selected ? Mono.sel : (dropping ? Mono.hover : Color.clear))
        .overlay(alignment: .top) { if inSelectedWeek { Rectangle().fill(Mono.faint).frame(height: 2) } }
        .overlay { Rectangle().strokeBorder(Mono.line, lineWidth: 0.5) }
        .contentShape(Rectangle())
        .onTapGesture(perform: action)
        .dropDestination(for: String.self) { ids, _ in
            ids.forEach { id in if let it = findItem(id) { store.move(it, to: date, part: nil) } }
            return true
        } isTargeted: { dropping = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: Lists view

struct ListsView: View {
    @ObservedObject private var store = CalendarStore.shared
    @ObservedObject private var prefs = CalendarPrefs.shared
    @AppStorage("junoCal.listFilter") private var filter = "today"
    @State private var add = ""
    @State private var addList = ""
    private let cal = Calendar.current

    private var items: [CalItem] {
        let open = store.allOpenDated + store.undated
        switch filter {
        case "today": return open.filter { $0.start.map { cal.isDateInToday($0) } ?? false || $0.overdue }
        case "scheduled": return open.filter { $0.start != nil }.sorted { $0.start! < $1.start! }
        case "overdue": return open.filter(\.overdue)
        case "done": return store.completed
        default: return open
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                ForEach([("today", "Today"), ("scheduled", "Scheduled"), ("overdue", "Overdue"), ("all", "All"), ("done", "Done")], id: \.0) { k, t in
                    Button(t) { filter = k }.buttonStyle(.plain)
                        .font(.system(size: 12, weight: filter == k ? .semibold : .regular))
                        .padding(.horizontal, 11).padding(.vertical, 4)
                        .foregroundStyle(filter == k ? Mono.bg : Mono.text)
                        .background(Capsule().fill(filter == k ? Mono.text : Mono.raised))
                }
            }
            .padding(14)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    let groups = Dictionary(grouping: items, by: \.source).sorted { $0.key < $1.key }
                    ForEach(groups, id: \.key) { name, list in
                        HStack(spacing: 6) {
                            Text(name.uppercased()).font(.system(size: 10.5, weight: .semibold)).tracking(0.6).foregroundStyle(Mono.muted)
                            Text("\(list.count)").font(.caption2).foregroundStyle(Mono.faint)
                            Rectangle().fill(Mono.line).frame(height: 1)
                        }
                        .padding(.top, 8)
                        ForEach(list) { ItemRow(item: $0) }
                    }
                    if items.isEmpty { Text("Nothing here.").foregroundStyle(Mono.muted).padding(.top, 8) }
                }
                .padding(.horizontal, 18).padding(.bottom, 12)
            }
            HStack(spacing: 8) {
                TextField("Add a reminder", text: $add)
                    .textFieldStyle(.plain)
                    .onSubmit { store.addUndated(add, listID: addList.isEmpty ? nil : addList); add = "" }
                    .padding(.horizontal, 12).frame(height: 30)
                    .background(Capsule().fill(Mono.raised)).overlay(Capsule().strokeBorder(Mono.line))
                Picker("", selection: $addList) {
                    Text("Juno picks").tag("")
                    ForEach(store.reminderLists, id: \.id) { Text($0.title).tag($0.id) }
                }
                .labelsHidden().fixedSize()
            }
            .padding(14)
            .overlay(alignment: .top) { Rectangle().fill(Mono.line).frame(height: 1) }
        }
    }
}

// MARK: Settings (popover and Settings > Assistant)

struct CalendarSettings: View {
    @ObservedObject private var store = CalendarStore.shared
    @ObservedObject private var prefs = CalendarPrefs.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("CALENDARS").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Mono.muted)
            ForEach(store.eventCalendars, id: \.id) { c in
                Toggle(c.title, isOn: Binding(get: { !prefs.hiddenCalendars.contains(c.id) },
                                              set: { on in if on { prefs.hiddenCalendars.remove(c.id) } else { prefs.hiddenCalendars.insert(c.id) } }))
            }
            Text("REMINDER LISTS").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Mono.muted).padding(.top, 4)
            ForEach(store.reminderLists, id: \.id) { l in
                Toggle(l.title, isOn: Binding(get: { !prefs.hiddenLists.contains(l.id) },
                                              set: { on in if on { prefs.hiddenLists.remove(l.id) } else { prefs.hiddenLists.insert(l.id) } }))
            }
            Text("DAY PARTS").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Mono.muted).padding(.top, 4)
            Stepper("Morning ends at \(prefs.morningEnd):00", value: $prefs.morningEnd, in: 9...14)
            Stepper("Afternoon ends at \(prefs.afternoonEnd):00", value: $prefs.afternoonEnd, in: max(prefs.morningEnd + 1, 15)...20)
            Text("New calendars and lists appear automatically and are shown.").font(.caption).foregroundStyle(Mono.faint)
        }
        .toggleStyle(.checkbox)
    }
}

// MARK: Drawers: that day's chats, and that day's notes and files

struct DayDrawer: View {
    let kind: CalendarView.Drawer
    let day: Date
    let close: () -> Void
    @ObservedObject private var history = HistoryStore.shared
    @EnvironmentObject var ui: UIState
    private let cal = Calendar.current

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(kind == .chat ? "Chats on \(day.formatted(.dateTime.day().month(.wide)))"
                                   : "\(day.formatted(.dateTime.day().month(.wide))) in the vault")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                MonoIconButton(symbol: "xmark", help: "Close", action: close)
            }
            .padding(14).padding(.top, 34)
            Rectangle().fill(Mono.line).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if kind == .chat { chats } else { vault }
                }
                .padding(14)
            }
        }
        .background(Mono.surface)
        .overlay(alignment: .trailing) { Rectangle().fill(Mono.line).frame(width: 1) }
        .shadow(color: .black.opacity(0.3), radius: 16, x: 6)
        .onAppear { if kind == .chat { history.reload() } }
    }

    @ViewBuilder private var chats: some View {
        let list = history.entries.filter { cal.isDate($0.date, inSameDayAs: day) }.sorted { $0.date < $1.date }
        if list.isEmpty { Text("No conversations with \(AssistantName.current) that day.").foregroundStyle(Mono.muted) }
        ForEach(list) { e in
            VStack(alignment: .leading, spacing: 3) {
                Text(e.date.formatted(date: .omitted, time: .shortened)).font(.caption).foregroundStyle(Mono.muted)
                Text(history.title(e)).font(.system(size: 12.5, weight: .medium))
                if !e.note.summary.isEmpty { Text(e.note.summary).font(.caption).foregroundStyle(Mono.muted).lineLimit(3) }
                Button("Open in History") { ui.tab = .history }.buttonStyle(.plain).font(.caption.weight(.semibold))
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(Mono.raised))
        }
    }

    @ViewBuilder private var vault: some View {
        let files = Self.files(on: day)
        if files.isEmpty { Text("Nothing in the vault or exports from that day.").foregroundStyle(Mono.muted) }
        ForEach(files, id: \.self) { u in
            Button {
                if u.pathExtension == "md" { Vault.open(u) } else { NSWorkspace.shared.activateFileViewerSelecting([u]) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: u.pathExtension == "md" ? "doc.text" : "doc")
                    VStack(alignment: .leading, spacing: 1) {
                        Text(u.deletingPathExtension().lastPathComponent).font(.system(size: 12.5)).lineLimit(1)
                        Text(u.deletingLastPathComponent().lastPathComponent).font(.caption2).foregroundStyle(Mono.muted)
                    }
                    Spacer()
                    Text(u.pathExtension == "md" ? "Obsidian" : "Finder").font(.caption2).foregroundStyle(Mono.muted)
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8).fill(Mono.raised))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    /// The journal note, conversation notes and exported files from that day.
    static func files(on day: Date) -> [URL] {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
        let ymd = f.string(from: day)
        let y = String(ymd.prefix(4)), m = String(ymd.dropFirst(5).prefix(2))
        let fm = FileManager.default
        var out: [URL] = []
        let journal = Vault.url.appendingPathComponent("Journal/\(y)/\(m)/\(ymd).md")
        if fm.fileExists(atPath: journal.path) { out.append(journal) }
        for folder in ["Sessions", "Assistant"] {
            let dir = Vault.url.appendingPathComponent("\(folder)/\(y)/\(m)", isDirectory: true)
            let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
            out += names.filter { $0.hasPrefix(ymd) && $0.hasSuffix(".md") }.sorted().map { dir.appendingPathComponent($0) }
        }
        let cal = Calendar.current
        if let ex = try? fm.contentsOfDirectory(at: JunoPaths.exports, includingPropertiesForKeys: [.creationDateKey]) {
            out += ex.filter { u in
                (try? u.resourceValues(forKeys: [.creationDateKey]).creationDate).flatMap { $0 }.map { cal.isDate($0, inSameDayAs: day) } ?? false
            }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        return out
    }
}
