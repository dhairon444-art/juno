import AppKit
import SwiftUI

// v0.11 (owner, 11 Dec 2026): Juno's tasks work like Orca items, "like this but for voice". Each task has a number,
// a title, an age and a status, grouped Needs you, In progress, Waiting, Planned and Closed. Tasks come from what
// Juno really does (tool calls, reminders filed, web searches, thinker work, check-ins and the questions she asks)
// and are kept across launches. Layout B: live work as small cards, the rest as rows.

enum JTStatus: String, Codable, CaseIterable {
    case needs, progress, waiting, planned, closed
    var title: String {
        switch self {
        case .needs: return "Needs you"
        case .progress: return "In progress"
        case .waiting: return "Waiting"
        case .planned: return "Planned"
        case .closed: return "Closed"
        }
    }
}

struct JTStep: Codable, Identifiable, Equatable {
    var id = UUID()
    var at = Date()
    var text: String
}

/// A question Juno asked: on its task (right panel) and in the transcript.
struct JTQuestion: Codable, Equatable {
    var text: String
    var options: [String]
    var recommended: Int?
    var confirm = false          // a yes/no confirmation before an action
    var answer: String?
    var how: String?             // "by voice", "on this Mac", "typed"
    var answeredAt: Date?
}

struct JTask: Codable, Identifiable, Equatable {
    var id: Int
    var title: String
    var kind: String             // talk, web, reminder, event, filed, thinker, checkin, question
    var status: JTStatus
    var created = Date()
    var updated = Date()
    var steps: [JTStep] = []
    var question: JTQuestion?
    var result: String?
    var reminderID: String?
    var due: Date?
    /// Seconds of work, set when an In progress task closes.
    var seconds: Double?
    var now: String? { steps.last?.text }
}

@MainActor
final class TaskBook: ObservableObject {
    static let shared = TaskBook()
    @Published private(set) var tasks: [JTask] = []
    private var next = 1
    private var saveWork: DispatchWorkItem?

    private struct File: Codable { var next: Int; var tasks: [JTask] }

    /// The owner's Juno keeps tasks.json; a test copy (another bundle ID) keeps its own, and demo runs keep nothing.
    private static var url: URL? {
        if UserDefaults.standard.string(forKey: "JunoDemo") != nil { return nil }
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Juno")
        let id = Bundle.main.bundleIdentifier ?? "local.personaplex.juno"
        return dir.appendingPathComponent(id == "local.personaplex.juno" ? "tasks.json" : "tasks-\(id).json")
    }

    init() {
        guard let u = Self.url, let d = try? Data(contentsOf: u) else { return }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        guard let f = try? dec.decode(File.self, from: d) else { return }
        tasks = f.tasks
        next = max(f.next, (f.tasks.map(\.id).max() ?? 0) + 1)
        // Work cut off by a quit or crash isn't running any more; questions from a closed session stay asked.
        for i in tasks.indices where tasks[i].status == .progress {
            tasks[i].status = .closed
            tasks[i].result = tasks[i].result ?? "Stopped when \(AssistantName.current) closed"
        }
    }

    // MARK: changes

    @discardableResult
    func open(_ title: String, kind: String, status: JTStatus = .progress, step: String? = nil) -> Int {
        let t = JTask(id: next, title: Self.tidy(title), kind: kind, status: status,
                      steps: step.map { [JTStep(text: $0)] } ?? [])
        next += 1
        tasks.append(t)
        save()
        return t.id
    }

    func update(_ id: Int, _ change: (inout JTask) -> Void) {
        guard let i = tasks.firstIndex(where: { $0.id == id }) else { return }
        change(&tasks[i])
        tasks[i].updated = Date()
        save()
    }

    func step(_ id: Int, _ text: String) {
        update(id) { t in
            if t.steps.last?.text == text { return }
            t.steps.append(JTStep(text: text))
            if t.status == .closed { t.status = .progress; t.result = nil }
        }
    }

    func finish(_ id: Int, result: String?) {
        update(id) { t in
            guard t.status == .progress else { return }
            t.status = .closed
            t.seconds = Date().timeIntervalSince(t.created)
            if let r = result?.trimmingCharacters(in: .whitespacesAndNewlines), !r.isEmpty { t.result = r }
        }
    }

    func ask(_ id: Int, _ q: JTQuestion) {
        update(id) { t in t.question = q; t.status = .needs; t.steps.append(JTStep(text: "Asked: \(q.text)")) }
    }

    func answer(_ id: Int, _ answer: String, how: String, close: Bool) {
        update(id) { t in
            t.question?.answer = answer
            t.question?.how = how
            t.question?.answeredAt = Date()
            t.steps.append(JTStep(text: "Answered \(how): \(answer)"))
            t.status = close ? .closed : .progress
            if close { t.result = "Answered: \(answer)" }
        }
    }

    func setStatus(_ id: Int, _ s: JTStatus) { update(id) { $0.status = s } }
    func remove(_ id: Int) { tasks.removeAll { $0.id == id }; save() }

    func checkin(_ kind: String) {
        let title = kind == "brief" ? "Morning check-in" : "Evening wrap-up"
        let id = open(title, kind: "checkin", status: .progress, step: kind == "brief" ? "Read today's reminders and calendar" : "Wrapped up the day")
        finish(id, result: kind == "brief" ? "Morning brief shown" : "Wrap-up shown")
    }

    /// Reminders Juno filed: Waiting while due today (or undated), Planned when later, Closed once ticked off anywhere.
    func syncReminders(_ open: [OpenTask]) {
        let endOfToday = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: Date()))!
        var changed = false
        for i in tasks.indices where (tasks[i].kind == "reminder" || tasks[i].kind == "filed") && tasks[i].status != .closed && tasks[i].status != .needs {
            let t = tasks[i]
            let match = open.first { r in t.reminderID.map { $0 == r.id } ?? (r.title.caseInsensitiveCompare(t.title) == .orderedSame) }
            if let r = match {
                let s: JTStatus = (r.due ?? .distantPast) >= endOfToday ? .planned : .waiting
                if t.reminderID != r.id || t.due != r.due || t.status != s {
                    tasks[i].reminderID = r.id; tasks[i].due = r.due; tasks[i].status = s; changed = true
                }
            } else if t.reminderID != nil {
                tasks[i].status = .closed
                tasks[i].result = "Done in Reminders"
                tasks[i].steps.append(JTStep(text: "Ticked off in Reminders"))
                tasks[i].updated = Date()
                changed = true
            }
        }
        if changed { save() }
    }

    // MARK: groups

    func group(_ s: JTStatus) -> [JTask] {
        let g = tasks.filter { $0.status == s }
        switch s {
        case .planned, .waiting: return g.sorted { ($0.due ?? .distantFuture, $1.id) < ($1.due ?? .distantFuture, $0.id) }
        default: return g.sorted { $0.updated > $1.updated }
        }
    }
    var needsCount: Int { tasks.filter { $0.status == .needs }.count }
    var runningCount: Int { tasks.filter { $0.status == .progress }.count }

    func demo(_ list: [JTask]) { tasks = list; next = (list.map(\.id).max() ?? 0) + 1 }

    // MARK: storage

    private func save() {
        // Closed tasks beyond the newest 300 fall off; open ones are always kept.
        let closed = tasks.filter { $0.status == .closed }.sorted { $0.updated > $1.updated }
        if closed.count > 300 {
            let drop = Set(closed.dropFirst(300).map(\.id))
            tasks.removeAll { drop.contains($0.id) }
        }
        guard let u = Self.url else { return }
        saveWork?.cancel()
        let snapshot = File(next: next, tasks: tasks)
        let w = DispatchWorkItem {
            let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted]
            guard let d = try? enc.encode(snapshot) else { return }
            try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? d.write(to: u, options: .atomic)
        }
        saveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: w)
    }

    /// A task title from what the owner said: first sentence, no filler, at most ~64 characters.
    static func tidy(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        t = t.replacingOccurrences(of: #"^(?i)(hey |ok(ay)? |so |um+,? |uh+,? )?(juno[, ]+)?(can you |could you |please |would you )?"#,
                                   with: "", options: .regularExpression)
        if let r = t.range(of: #"[.?!](\s|$)"#, options: .regularExpression), t.distance(from: t.startIndex, to: r.lowerBound) > 12 {
            t = String(t[..<r.lowerBound])
        }
        t = t.trimmingCharacters(in: CharacterSet(charactersIn: " .?!,"))
        if t.count > 64 { t = String(t.prefix(62)).trimmingCharacters(in: .whitespaces) + "…" }
        return t.isEmpty ? "Task" : t.prefix(1).uppercased() + t.dropFirst()
    }

    /// "now", "4m", "2h", "3d"; for reminders, the due time ("7 pm", "Fri", "18 Dec").
    static func age(_ t: JTask) -> String {
        if let d = t.due, t.status == .waiting || t.status == .planned {
            let cal = Calendar.current
            if cal.isDateInToday(d) { return d.formatted(.dateTime.hour().minute()).lowercased().replacingOccurrences(of: ":00", with: "") }
            if d < Date() { return "overdue" }
            if d.timeIntervalSinceNow < 6 * 86400 { return d.formatted(.dateTime.weekday(.abbreviated)) }
            return d.formatted(.dateTime.day().month(.abbreviated))
        }
        let s = Date().timeIntervalSince(t.status == .closed ? t.updated : t.created)
        if s < 60 { return "now" }
        if s < 3600 { return "\(Int(s / 60))m" }
        if s < 86400 { return "\(Int(s / 3600))h" }
        return "\(Int(s / 86400))d"
    }
}

// MARK: - Transcript rows (the compact, collapsible lines between your words and Juno's reply)

struct WorkRow: Identifiable, Equatable {
    enum Kind: String { case worked, web, reminder, event, filed, file, thinker }
    let id = UUID()
    var kind: Kind
    var title: String
    var detail = ""
    var lines: [String] = []
    var start = Date()
    var end: Date?
    var tool = ""
    var symbol: String {
        switch kind {
        case .worked, .thinker: return ""
        case .web: return "globe"
        case .reminder, .filed: return "checklist"
        case .event: return "calendar"
        case .file: return "doc"
        }
    }
}

/// A question card in the transcript (on the reply that asked it).
struct AskedCard: Equatable {
    var question: JTQuestion
    var taskID: Int?
}

// MARK: - Status marks (shape, not colour)

struct StatusMark: View {
    let status: JTStatus
    var size: CGFloat = 11
    var body: some View {
        ZStack {
            switch status {
            case .needs:
                Circle().fill(Mono.text)
            case .progress:
                Circle().strokeBorder(Mono.text, lineWidth: 1.3)
                HalfDisc().fill(Mono.text).padding(2.2)
            case .waiting:
                Circle().strokeBorder(Mono.text, lineWidth: 1.3)
                Capsule().fill(Mono.text).frame(width: size * 0.42, height: 1.3)
            case .planned:
                Circle().strokeBorder(Mono.text, style: StrokeStyle(lineWidth: 1.1, dash: [1.8, 1.5]))
            case .closed:
                Circle().strokeBorder(Mono.muted, lineWidth: 1.1)
                Image(systemName: "checkmark").font(.system(size: size * 0.5, weight: .bold)).foregroundStyle(Mono.muted)
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel(status.title)
    }
}

private struct HalfDisc: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.midX, y: r.minY))
        p.addArc(center: CGPoint(x: r.midX, y: r.midY), radius: r.width / 2, startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: false)
        p.closeSubpath()
        return p
    }
}

/// Wraps option buttons onto as many lines as they need.
struct FlowRow: Layout {
    var spacing: CGFloat = 6
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposal.width ?? 400
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
        for s in subviews {
            let z = s.sizeThatFits(.init(width: w, height: nil))
            if x > 0 && x + z.width > w { y += line + spacing; x = 0; line = 0 }
            x += z.width + spacing; line = max(line, z.height); widest = max(widest, x - spacing)
        }
        return CGSize(width: proposal.width ?? widest, height: y + line)
    }
    func placeSubviews(in b: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = b.minX, y = b.minY, line: CGFloat = 0
        for s in subviews {
            let z = s.sizeThatFits(.init(width: b.width, height: nil))
            if x > b.minX && x + z.width > b.maxX { y += line + spacing; x = b.minX; line = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: .init(width: min(z.width, b.width), height: z.height))
            x += z.width + spacing; line = max(line, z.height)
        }
    }
}

// MARK: - The question card (task panel and transcript)

struct QuestionCard: View {
    let question: JTQuestion
    var taskID: Int?
    var showQuestion = true
    var compact = false
    @EnvironmentObject var web: WebController
    @State private var own = ""

    /// The engine is waiting on this very question (or confirmation) right now.
    private var live: Bool {
        guard web.live else { return false }
        if question.confirm { return web.confirm != nil }
        return web.choice.map { $0.question == question.text && $0.answered == nil } ?? false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if showQuestion {
                Text(question.text).font(.system(size: compact ? 11.5 : 12, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let a = question.answer {
                HStack(spacing: 4) {
                    Text("Answered:").foregroundStyle(Mono.muted)
                    Text(a).fontWeight(.medium).lineLimit(2)
                    Text("· \(question.how ?? "by voice")" + (question.answeredAt.map { " · " + $0.formatted(date: .omitted, time: .shortened) } ?? ""))
                        .foregroundStyle(Mono.muted).lineLimit(1)
                }
                .font(.system(size: 11))
            } else {
                FlowRow(spacing: 6) {
                    ForEach(Array(question.options.enumerated()), id: \.offset) { i, o in
                        OptionButton(text: o, recommended: question.recommended == i) { pick(i, o) }
                            .keyboardShortcut(!compact && live && i < 9 ? KeyboardShortcut(KeyEquivalent(Character(String(i + 1))), modifiers: []) : nil)
                    }
                }
                if !question.confirm {
                    TextField(compact ? "Your own words…" : "Or say it in your own words…", text: $own)
                        .textFieldStyle(.plain).font(.system(size: 11.5))
                        .padding(.horizontal, 8).frame(height: 24)
                        .background(RoundedRectangle(cornerRadius: 7).fill(Mono.bg))
                        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Mono.line))
                        .onSubmit(sendOwn)
                }
                if !compact {
                    Text(live ? "Or answer out loud." : "Asked earlier: your answer goes to \(AssistantName.current) as a new message.")
                        .font(.system(size: 10.5)).foregroundStyle(Mono.faint)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func pick(_ i: Int, _ text: String) {
        if question.confirm {
            if live { web.answer(i == 0) }
            if let id = taskID { TaskBook.shared.answer(id, text, how: "on this Mac", close: i != 0) }
            return
        }
        if live { web.answerHow = "on this Mac"; web.choose(i) }
        else { answerLater(text) }
    }

    private func sendOwn() {
        let t = own.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        own = ""
        if live { web.answerHow = "typed"; web.choose(-1, text: t) } else { answerLater(t) }
    }

    /// A question from an earlier session: the answer goes to Juno as a typed message, and the task closes.
    private func answerLater(_ text: String) {
        web.sayOrStart("About your question \"\(question.text)\": \(text)")
        if let id = taskID { TaskBook.shared.answer(id, text, how: "typed later", close: true) }
    }
}

struct OptionButton: View {
    let text: String
    var recommended = false
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(text).font(.system(size: 11.5)).lineLimit(2).multilineTextAlignment(.leading)
                if recommended {
                    Rectangle().fill(Mono.line).frame(width: 1, height: 11)
                    Text("recommended").font(.system(size: 9.5)).foregroundStyle(Mono.muted)
                }
            }
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 7).fill(hover ? Mono.hover : Mono.bg))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(recommended ? Mono.text : Mono.line, lineWidth: recommended ? 1.2 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(recommended ? "\(AssistantName.current) recommends this" : text)
        .accessibilityLabel(recommended ? "\(text), recommended" : text)
    }
}

// MARK: - Right panel: tasks by group, then Check-ins and Suggestions (like Orca Home)

struct TasksHome: View {
    var full = false
    @ObservedObject private var book = TaskBook.shared
    @ObservedObject private var store = AssistantStore.shared
    @EnvironmentObject var web: WebController
    @AppStorage("junoTasks.plannedOpen") private var plannedOpen = false
    @AppStorage("junoTasks.closedOpen") private var closedOpen = true
    @State private var closedAll = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if book.tasks.isEmpty {
                Text("What \(AssistantName.current) does shows here as tasks: searches, reminders, questions and check-ins.")
                    .font(.system(size: 11.5)).foregroundStyle(Mono.muted).fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 4)
            }
            let needs = book.group(.needs)
            if !needs.isEmpty {
                header("Needs you")
                ForEach(needs) { TaskCardView(task: $0) }
            }
            let running = book.group(.progress)
            if !running.isEmpty {
                header("In progress")
                ForEach(running) { TaskCardView(task: $0) }
            }
            let waiting = book.group(.waiting)
            if !waiting.isEmpty {
                header("Waiting")
                ForEach(waiting) { TaskRowView(task: $0) }
            }
            let planned = book.group(.planned)
            if !planned.isEmpty {
                header("Planned", count: planned.count, open: $plannedOpen)
                if plannedOpen { ForEach(planned) { TaskRowView(task: $0) } }
            }
            let closed = book.group(.closed)
            if !closed.isEmpty {
                header("Closed", count: closed.count, open: $closedOpen)
                if closedOpen {
                    ForEach(closedAll ? closed : Array(closed.prefix(5))) { TaskRowView(task: $0) }
                    if closed.count > 5 {
                        Button(closedAll ? "Show fewer" : "Show \(closed.count - 5) more") { closedAll.toggle() }
                            .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Mono.muted)
                            .padding(.leading, 49).padding(.vertical, 3)
                    }
                }
            }
            header("Check-ins")
            CheckinRow(kind: "brief")
            CheckinRow(kind: "wrapup")
            let sugg = suggestions
            if !sugg.isEmpty {
                header("Suggestions")
                ForEach(sugg, id: \.0) { s in SuggestionRow(text: s.0, action: s.1) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func header(_ t: String, count: Int? = nil, open: Binding<Bool>? = nil) -> some View {
        Group {
            if let open {
                Button { withAnimation(.snappy(duration: 0.2)) { open.wrappedValue.toggle() } } label: {
                    HStack(spacing: 4) {
                        Text(t).fontWeight(.semibold)
                        if let count { Text("\(count)").monospacedDigit() }
                        Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
                            .rotationEffect(.degrees(open.wrappedValue ? 90 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(t), \(count ?? 0). \(open.wrappedValue ? "Fold" : "Unfold")")
            } else {
                Text(t).fontWeight(.semibold)
            }
        }
        .font(.system(size: 11)).foregroundStyle(Mono.muted)
        .padding(.top, 10).padding(.bottom, 3).padding(.horizontal, 2)
    }

    /// A few useful next steps from the real state: open questions, reminders due today, overdue ones.
    private var suggestions: [(String, () -> Void)] {
        var out: [(String, () -> Void)] = []
        let soon = book.group(.waiting).filter { $0.due.map { Calendar.current.isDateInToday($0) && $0 > Date() } ?? false }
        for t in soon.prefix(2) {
            let when = t.due!.formatted(.dateTime.hour().minute()).lowercased().replacingOccurrences(of: ":00", with: "")
            out.append(("\(t.title) before \(when)", { [web] in web.sayOrStart("Help me with \(t.title)") }))
        }
        if !store.overdue.isEmpty {
            let n = store.overdue.count
            out.append(("Reschedule \(n) overdue reminder\(n == 1 ? "" : "s")", { [web] in web.sayOrStart("Help me reschedule my overdue reminders") }))
        }
        if store.dueToday.isEmpty && store.overdue.isEmpty && book.needsCount == 0 && !store.events.isEmpty {
            if let e = store.events.first(where: { $0.start > Date() && Calendar.current.isDateInToday($0.start) }) {
                out.append(("Get ready for \(e.title)", { [web] in web.sayOrStart("Help me get ready for \(e.title)") }))
            }
        }
        return Array(out.prefix(4))
    }
}

/// Needs you and In progress: a small card. Needs you carries its question; In progress, its current step and a thin moving line.
struct TaskCardView: View {
    let task: JTask
    @State private var open = false
    @State private var hover = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { withAnimation(.snappy(duration: 0.2)) { open.toggle() } } label: {
                HStack(spacing: 6) {
                    StatusMark(status: task.status)
                    Text("#\(task.id)").font(.system(size: 11).monospacedDigit()).foregroundStyle(Mono.muted)
                    Text(task.title).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 4)
                    TaskAge(task: task)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if task.status == .needs, let q = task.question, q.answer == nil {
                QuestionCard(question: q, taskID: task.id, compact: true)
            } else if task.status == .progress {
                Text(task.now.map { "Step \(task.steps.count) · \($0)" } ?? "Starting")
                    .font(.system(size: 10.5)).foregroundStyle(Mono.muted).lineLimit(1).padding(.leading, 17)
                WorkingLine().padding(.leading, 17)
            }
            if open { TaskDetail(task: task).padding(.leading, 17) }
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 9).fill(hover ? Mono.hover : Mono.bg))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Mono.line))
        .padding(.vertical, 2)
        .onHover { hover = $0 }
        .contextMenu { TaskMenu(task: task) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Task \(task.id), \(task.status.title): \(task.title)")
    }
}

/// A thin line with a short bright segment travelling along it (still when Reduce Motion is on).
struct WorkingLine: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { tl in
            Canvas { ctx, size in
                let y = size.height / 2
                var base = Path(); base.move(to: CGPoint(x: 0, y: y)); base.addLine(to: CGPoint(x: size.width, y: y))
                ctx.stroke(base, with: .color(Mono.line), lineWidth: 2)
                let f = reduceMotion ? 0.3 : (tl.date.timeIntervalSinceReferenceDate * 0.45).truncatingRemainder(dividingBy: 1)
                let w = size.width * 0.28
                let x = -w + (size.width + w) * f
                var seg = Path(); seg.move(to: CGPoint(x: max(0, x), y: y)); seg.addLine(to: CGPoint(x: min(size.width, x + w), y: y))
                ctx.stroke(seg, with: .color(Mono.text), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            }
        }
        .frame(height: 4)
        .accessibilityHidden(true)
    }
}

/// Waiting, Planned and Closed: one Orca-style row; click to open its steps.
struct TaskRowView: View {
    let task: JTask
    @State private var open = false
    @State private var hover = false
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { withAnimation(.snappy(duration: 0.2)) { open.toggle() } } label: {
                HStack(spacing: 6) {
                    StatusMark(status: task.status)
                    Text("#\(task.id)").font(.system(size: 11).monospacedDigit()).foregroundStyle(Mono.muted)
                        .frame(minWidth: 26, alignment: .leading)
                    Text(task.title).font(.system(size: 12)).lineLimit(1).truncationMode(.tail)
                        .foregroundStyle(task.status == .closed ? Mono.muted : Mono.text)
                    Spacer(minLength: 4)
                    TaskAge(task: task)
                }
                .padding(.horizontal, 4).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 6).fill(hover ? Mono.hover : .clear))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hover = $0 }
            if open { TaskDetail(task: task).padding(.leading, 21).padding(.bottom, 4) }
        }
        .contextMenu { TaskMenu(task: task) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Task \(task.id), \(task.status.title): \(task.title)")
    }
}

struct TaskAge: View {
    let task: JTask
    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { _ in
            HStack(spacing: 5) {
                Circle().fill(Mono.muted).frame(width: 3.5, height: 3.5)
                Text(TaskBook.age(task)).font(.system(size: 10.5).monospacedDigit())
            }
            .foregroundStyle(Mono.muted)
        }
        .fixedSize()
    }
}

/// A task opened: its steps with times, the question and answer, and the result.
struct TaskDetail: View {
    let task: JTask
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(task.steps.suffix(12)) { s in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(s.at.formatted(date: .omitted, time: .shortened)).font(.system(size: 10).monospacedDigit()).foregroundStyle(Mono.faint)
                    Text(s.text).font(.system(size: 11)).foregroundStyle(Mono.muted).lineLimit(3)
                }
            }
            if let r = task.result {
                Text(r).font(.system(size: 11)).foregroundStyle(Mono.text).lineLimit(4).fixedSize(horizontal: false, vertical: true)
            }
            if let s = task.seconds, s >= 1 {
                Text("Worked for \(TaskTime.span(s))").font(.system(size: 10.5)).foregroundStyle(Mono.faint)
            }
        }
        .textSelection(.enabled)
    }
}

struct TaskMenu: View {
    let task: JTask
    var body: some View {
        if task.status != .closed { Button("Close") { TaskBook.shared.setStatus(task.id, .closed) } }
        else { Button("Reopen") { TaskBook.shared.setStatus(task.id, task.reminderID == nil ? .waiting : .waiting) } }
        Button("Copy title") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(task.title, forType: .string) }
        Divider()
        Button("Remove") { TaskBook.shared.remove(task.id) }
    }
}

struct CheckinRow: View {
    let kind: String
    @ObservedObject private var store = AssistantStore.shared
    @State private var hover = false
    var body: some View {
        let time = kind == "brief" ? store.briefTime : store.wrapupTime
        Button { store.onCheckinDue?(kind) } label: {
            HStack(spacing: 8) {
                Image(systemName: kind == "brief" ? "sun.max" : "moon").font(.system(size: 11)).foregroundStyle(Mono.muted).frame(width: 14)
                Text(kind == "brief" ? "Morning brief" : "Evening wrap-up").font(.system(size: 12))
                Spacer(minLength: 4)
                Text(store.checkinsOn ? TaskTime.clock(time) : "Off").font(.system(size: 10.5).monospacedDigit()).foregroundStyle(Mono.muted)
            }
            .padding(.horizontal, 4).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6).fill(hover ? Mono.hover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("Runs every day at \(TaskTime.clock(time)). Click to run it now; say \"move my morning brief to 8\" to change the time.")
        .contextMenu {
            Button("Run now") { store.onCheckinDue?(kind) }
            Button(store.checkinsOn ? "Turn check-ins off" : "Turn check-ins on") { store.checkinsOn.toggle() }
        }
    }
}

struct SuggestionRow: View {
    let text: String
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Text(text).font(.system(size: 12)).lineLimit(2).multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 26).padding(.trailing, 4).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 6).fill(hover ? Mono.hover : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("Ask \(AssistantName.current) to do this")
    }
}

enum TaskTime {
    static func span(_ s: Double) -> String {
        s < 60 ? "\(max(1, Int(s.rounded())))s" : "\(Int(s / 60))m \(Int(s.truncatingRemainder(dividingBy: 60)))s"
    }
    /// "08:30" -> "8:30 AM" in the owner's locale.
    static func clock(_ hhmm: String) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "HH:mm"
        guard let d = f.date(from: hhmm) else { return hhmm }
        return d.formatted(date: .omitted, time: .shortened)
    }
}

// MARK: - Transcript (Talk, layout B): your words as bubbles, Juno's as text, work as compact rows between

struct TalkTranscript: View {
    @EnvironmentObject var web: WebController
    var body: some View {
        let lines = web.turnsFor("")
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    // Earlier talks from this session stay above, each closed by a divider (History has them all).
                    ForEach(web.pastTalks) { past in
                        ForEach(past.turns) { TranscriptTurn(turn: $0, streaming: false) }
                        TalkDivider(ended: past.ended)
                    }
                    ForEach(lines) { t in
                        TranscriptTurn(turn: t, streaming: t.id == lines.last?.id && [.thinking, .checking, .working, .speaking].contains(web.state)).id(t.id)
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(.horizontal, 22).padding(.vertical, 12)
                .frame(maxWidth: 720)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: lines) { _, _ in follow(proxy) }
            .onChange(of: web.pastTalks.count) { _, _ in follow(proxy) }
            .onAppear { follow(proxy) }
        }
    }
}

extension TalkTranscript {
    /// Newest at the bottom: again once replies have measured their height (they render a moment later).
    func follow(_ proxy: ScrollViewProxy) {
        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("end", anchor: .bottom) }
        for d in [0.35, 1.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + d) { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("end", anchor: .bottom) } }
        }
    }
}

/// Between two talks: a thin line with "New talk · 6:42 PM".
struct TalkDivider: View {
    let ended: Date
    var body: some View {
        HStack(spacing: 8) {
            Rectangle().fill(Mono.line).frame(height: 1)
            Text("New talk · \(ended.formatted(date: .omitted, time: .shortened))").font(.system(size: 10.5)).foregroundStyle(Mono.faint).fixedSize()
            Rectangle().fill(Mono.line).frame(height: 1)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("New talk started at \(ended.formatted(date: .omitted, time: .shortened))")
    }
}

struct TranscriptTurn: View {
    let turn: Turn
    var streaming = false
    @EnvironmentObject var web: WebController
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        if turn.speaker == .you {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Spacer(minLength: 70)
                    Text(turn.text).font(.system(size: 12.5))
                        .textSelection(.enabled)
                        .padding(.horizontal, 11).padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Mono.you))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Mono.line))
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("You said: \(turn.text)")
                ForEach(turn.work) { WorkRowView(row: $0) }
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                if let lens = turn.lens { Text("\(lens) lens").font(.system(size: 10.5)).foregroundStyle(Mono.muted) }
                // The same Markdown renderer as Chat (tables, lists, code, diagrams), so replies look alike in both.
                if !turn.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !turn.blocks.isEmpty {
                    if scheme == .dark {
                        ReplyView(markdown: ReplyView.document(turn.text, turn.blocks), final: !streaming)
                    } else {
                        // The reply renderer is dark-only for now: in light mode, plain text with inline Markdown.
                        Text((try? AttributedString(markdown: ReplyView.document(turn.text, turn.blocks),
                                                    options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(turn.text))
                            .font(.system(size: 13.5)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if turn.interrupted { Text("Interrupted").font(.system(size: 10.5)).foregroundStyle(Mono.faint) }
                if web.doItText != nil, turn.id == web.turns.last?.id {
                    Button("Do it") { web.doIt() }.buttonStyle(.plain).font(.system(size: 11.5, weight: .medium))
                        .padding(.horizontal, 10).frame(height: 24)
                        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Mono.text))
                }
                if !turn.sources.isEmpty { SourcesRow(sources: turn.sources) }
                ForEach(turn.files, id: \.self) { FileRow(url: $0) }
                if let a = turn.asked { AskedRow(card: a) }
            }
        }
    }
}

/// One compact line: "Worked for 13s >", "Searched the web: …", "Added to Reminders: …". Click to open.
struct WorkRowView: View {
    let row: WorkRow
    @State private var open = false
    @State private var hover = false
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Button { withAnimation(.snappy(duration: 0.18)) { open.toggle() } } label: {
                HStack(spacing: 6) {
                    if row.symbol.isEmpty { MiniWave(active: row.end == nil).frame(width: 13, height: 9) }
                    else { Image(systemName: row.symbol).font(.system(size: 10.5)).frame(width: 13) }
                    title
                    if !row.lines.isEmpty || row.kind == .worked {
                        Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
                            .rotationEffect(.degrees(open ? 90 : 0))
                    }
                }
                .font(.system(size: 11.5)).foregroundStyle(hover ? Mono.text : Mono.muted)
                .padding(.horizontal, 4).padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 6).fill(hover ? Mono.hover : .clear))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hover = $0 }
            if open {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(row.lines.enumerated()), id: \.offset) { _, l in
                        Text(l).font(.system(size: 11)).foregroundStyle(Mono.muted).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    }
                    if row.lines.isEmpty { Text("No steps recorded").font(.system(size: 11)).foregroundStyle(Mono.faint) }
                }
                .textSelection(.enabled)
                .padding(.leading, 10)
                .overlay(alignment: .leading) { Rectangle().fill(Mono.line).frame(width: 1) }
                .padding(.leading, 10)
            }
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var title: some View {
        if row.kind == .worked {
            if let e = row.end {
                Text("Worked for \(TaskTime.span(e.timeIntervalSince(row.start)))")
            } else {
                TimelineView(.periodic(from: .now, by: 1)) { tl in
                    Text("Working · \(TaskTime.span(tl.date.timeIntervalSince(row.start)))").monospacedDigit()
                }
            }
        } else {
            HStack(spacing: 4) {
                Text(row.title + (row.detail.isEmpty ? "" : ":"))
                if !row.detail.isEmpty { Text(row.detail).foregroundStyle(Mono.text).lineLimit(1).truncationMode(.tail) }
            }
        }
    }
}

/// The voice line in miniature: Juno's mark for work rows (moves while she works).
struct MiniWave: View {
    var active = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 20, paused: !active || reduceMotion)) { tl in
            Canvas { ctx, s in
                let t = active && !reduceMotion ? tl.date.timeIntervalSinceReferenceDate * 4 : 0.8
                let a = s.height * 0.38 * sin(t), b = s.height * 0.38 * sin(t + 1.6)
                var p = Path()
                p.move(to: CGPoint(x: 0, y: s.height / 2))
                p.addCurve(to: CGPoint(x: s.width * 0.5, y: s.height / 2 + b), control1: CGPoint(x: s.width * 0.15, y: s.height / 2 - a), control2: CGPoint(x: s.width * 0.35, y: s.height / 2 - a))
                p.addCurve(to: CGPoint(x: s.width, y: s.height / 2), control1: CGPoint(x: s.width * 0.65, y: s.height / 2 + b), control2: CGPoint(x: s.width * 0.85, y: s.height / 2))
                ctx.stroke(p, with: .color(Mono.muted), style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
            }
        }
        .accessibilityHidden(true)
    }
}

/// "Asked: …" in the transcript; open with options while it waits, folded to the answer once given.
struct AskedRow: View {
    let card: AskedCard
    @ObservedObject private var book = TaskBook.shared
    @State private var open = true
    var body: some View {
        // The task holds the latest answer (it may come by voice, here, or from the panel).
        let q = card.taskID.flatMap { id in book.tasks.first { $0.id == id }?.question } ?? card.question
        VStack(alignment: .leading, spacing: 5) {
            Button { withAnimation(.snappy(duration: 0.18)) { open.toggle() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: q.confirm ? "hand.raised" : "bubble.left").font(.system(size: 10.5)).frame(width: 13)
                    Text(q.confirm ? "Asked to confirm:" : "Asked:")
                    Text(q.text).foregroundStyle(Mono.text).lineLimit(1).truncationMode(.tail)
                    Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).rotationEffect(.degrees(open ? 90 : 0))
                }
                .font(.system(size: 11.5)).foregroundStyle(Mono.muted)
                .padding(.horizontal, 4).padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                QuestionCard(question: q, taskID: card.taskID, showQuestion: false)
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Mono.surface))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Mono.line))
                    .frame(maxWidth: 520, alignment: .leading)
                    .padding(.leading, 21)
            }
        }
    }
}
