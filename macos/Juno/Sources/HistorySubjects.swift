import AppKit
import SwiftUI

// v0.17 History by subject, and a calendar (owner, 12 Dec 2026): a row of subject tabs built from what the owner has
// talked about (SubjectIndex), and a List / Calendar switch: the month view lists each day's talks, three then
// "+N more"; picking a subject filters the calendar too. Today is marked; the arrows and Today move between months.

struct SubjectTabs: View {
    @Binding var selection: String?
    let total: Int
    @ObservedObject private var index = SubjectIndex.shared
    @State private var renaming: String?
    @State private var newName = ""

    var body: some View {
        FlowRow(spacing: 6) {
            chip("All", count: total, on: selection == nil) { selection = nil }
            ForEach(index.tabs, id: \.name) { t in
                chip(t.name, count: t.count, on: selection == t.name) { selection = selection == t.name ? nil : t.name }
                    .contextMenu {
                        if t.name != SubjectIndex.other {
                            Button("Rename…") { newName = t.name; renaming = t.name }
                            Menu("Merge into") {
                                ForEach(index.tabs.map(\.name).filter { $0 != t.name && $0 != SubjectIndex.other }, id: \.self) { o in
                                    Button(o) { index.merge(t.name, into: o); if selection == t.name { selection = o } }
                                }
                            }
                        }
                    }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .popover(isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Rename subject").font(.headline)
                TextField("Name", text: $newName).textFieldStyle(.roundedBorder).frame(width: 220)
                    .onSubmit(commit)
                HStack { Spacer(); Button("Cancel") { renaming = nil }; Button("Rename", action: commit).keyboardShortcut(.defaultAction) }
            }
            .padding(14)
            .junoSheet()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Subjects")
    }

    private func commit() {
        if let r = renaming { index.rename(r, to: newName); if selection == r { selection = newName } }
        renaming = nil
    }

    private func chip(_ name: String, count: Int, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(name).font(.system(size: 11.5, weight: on ? .medium : .regular)).lineLimit(1)
                Text("\(count)").font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(on ? Mono.bg.opacity(0.75) : Mono.faint)
            }
            .foregroundStyle(on ? Mono.bg : Mono.text)
            .padding(.horizontal, 10).frame(height: 24)
            .background(Capsule().fill(on ? Mono.text : .clear))
            .overlay(Capsule().strokeBorder(on ? .clear : Mono.faint.opacity(0.45)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(name == SubjectIndex.other ? "Talks whose subject came up only once, and talks without a map" : "Talks about \(name.lowercased())")
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

struct HistoryMonthCalendar: View {
    let entries: [HistoryEntry]
    let open: (URL) -> Void
    let showDay: (Date) -> Void
    @ObservedObject private var store = HistoryStore.shared
    @ObservedObject private var subjects = SubjectIndex.shared
    @ObservedObject private var index = ConversationIndex.shared
    @State private var month = Calendar.current.date(from: Calendar.current.dateComponents([.year, .month], from: Date())) ?? Date()

    private var cal: Calendar { Calendar.current }

    var body: some View {
        let start = cal.date(byAdding: .day, value: -((cal.component(.weekday, from: month) - cal.firstWeekday + 7) % 7), to: month) ?? month
        let days = (0..<42).compactMap { cal.date(byAdding: .day, value: $0, to: start) }
        let weeks = days.last.map { cal.isDate($0, equalTo: month, toGranularity: .month) } == false && days[35...].allSatisfy({ !cal.isDate($0, equalTo: month, toGranularity: .month) }) ? 5 : 6
        var byDay: [Date: [HistoryEntry]] = [:]
        for e in entries { byDay[cal.startOfDay(for: e.date), default: []].append(e) }
        for k in byDay.keys { byDay[k]?.sort { $0.date < $1.date } }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text(month.formatted(.dateTime.month(.wide).year())).font(.title2.weight(.semibold))
                Button { shift(-1) } label: { Image(systemName: "chevron.left") }.buttonStyle(.borderless).help("Previous month")
                Button { shift(1) } label: { Image(systemName: "chevron.right") }.buttonStyle(.borderless).help("Next month")
                Button("Today") { month = cal.date(from: cal.dateComponents([.year, .month], from: Date())) ?? Date() }.buttonStyle(.borderless)
                Spacer()
            }
            Text("Each day lists its conversations. Click one to open it.").font(.callout).foregroundStyle(Mono.muted)
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    ForEach(0..<7, id: \.self) { i in
                        Text(cal.shortWeekdaySymbols[(i + cal.firstWeekday - 1) % 7].uppercased())
                            .font(.system(size: 10.5, weight: .medium)).kerning(0.8).foregroundStyle(Mono.muted)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8).padding(.vertical, 7)
                    }
                }
                Rectangle().fill(Mono.faint.opacity(0.45)).frame(height: 1)
                ForEach(0..<weeks, id: \.self) { w in
                    HStack(spacing: 0) {
                        ForEach(0..<7, id: \.self) { i in
                            let d = days[w * 7 + i]
                            cell(d, byDay[cal.startOfDay(for: d)] ?? [])
                            if i < 6 { Rectangle().fill(Mono.faint.opacity(0.45)).frame(width: 1) }
                        }
                    }
                    .frame(maxHeight: .infinity)
                    if w < weeks - 1 { Rectangle().fill(Mono.faint.opacity(0.45)).frame(height: 1) }
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Mono.faint.opacity(0.45)))
            .frame(maxHeight: .infinity)
        }
    }

    private func shift(_ n: Int) {
        withAnimation(.easeOut(duration: 0.18)) { month = cal.date(byAdding: .month, value: n, to: month) ?? month }
    }

    private func cell(_ d: Date, _ talks: [HistoryEntry]) -> some View {
        let inMonth = cal.isDate(d, equalTo: month, toGranularity: .month)
        let today = cal.isDateInToday(d)
        return VStack(alignment: .leading, spacing: 4) {
            Text("\(cal.component(.day, from: d))").font(.system(size: 11.5, weight: today ? .semibold : .regular).monospacedDigit())
                .foregroundStyle(today ? Mono.bg : (inMonth ? Mono.text : Mono.faint))
                .padding(.horizontal, today ? 6 : 0).frame(height: 18)
                .background(Capsule().fill(today ? Mono.text : .clear))
            ForEach(talks.prefix(3)) { e in talk(e) }
            if talks.count > 3 {
                Button("+\(talks.count - 3) more") { showDay(d) }.buttonStyle(.plain)
                    .font(.system(size: 10.5)).foregroundStyle(Mono.muted).help("Show all \(talks.count) talks of this day in the list")
            }
            Spacer(minLength: 0)
        }
        .padding(7)
        .frame(maxWidth: .infinity, minHeight: 92, maxHeight: .infinity, alignment: .topLeading)
        .opacity(inMonth ? 1 : 0.55)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(d.formatted(date: .complete, time: .omitted) + ", \(talks.count) conversation\(talks.count == 1 ? "" : "s")")
    }

    /// v0.17.2 (owner): a talk in a day cell is named by its topics in short, never by its date (the cell shows
    /// the day): the map's topics, else the gist of its summary, else what you asked first.
    private func topics(_ e: HistoryEntry) -> String { store.autoTitle(e) }

    /// "The user asked Juno to recap today's reminders and tasks." -> "Recap today's reminders · tasks"
    static func gist(_ s: String) -> String? {
        var t = s.components(separatedBy: CharacterSet(charactersIn: ".?!\n")).first ?? ""
        let lead = #"^\s*(the user|user)?\s*(asked|wanted|requested|inquired|enquired|confirmed|tested|checked|discussed|talked|said|was|is)?\s*(juno|the assistant)?\s*(to|about|for|whether|if|that|on)?\s*"#
        t = t.replacingOccurrences(of: lead, with: "", options: [.regularExpression, .caseInsensitive])
        // v0.19: "expressed interest in planning a short Sunday hike" -> "short Sunday hike"
        t = t.replacingOccurrences(of: #"^(expressed|showed|shared|had)\s+(an\s+|some\s+)?(interest|curiosity)\s+(in|about)\s+"#, with: "", options: [.regularExpression, .caseInsensitive])
        t = t.replacingOccurrences(of: #"^(wants?|wanted|would like|needs?|needed|was looking|is looking)\s+(to|for)\s+"#, with: "", options: [.regularExpression, .caseInsensitive])
        t = t.replacingOccurrences(of: #"^(please\s+)?(help me|i want to|i'd like to|i would like to|let's|let us)\s+(to\s+)?"#, with: "", options: [.regularExpression, .caseInsensitive])
        t = t.replacingOccurrences(of: #"^(planning|plan|organising|organizing|finding|find|getting|get|learning about|learn about|help(ing)?( with| to)?)\s+(a|an|the|some)?\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
        t = t.replacingOccurrences(of: #"^((hey|hi|hello|okay|ok|so|uh|um|yeah|juno|please)[,\s]+)+"#, with: "", options: [.regularExpression, .caseInsensitive])
        t = t.replacingOccurrences(of: #"^(can|could|would|will) you (please )?(uh |um )?"#, with: "", options: [.regularExpression, .caseInsensitive])
        let parts = t.components(separatedBy: CharacterSet(charactersIn: ",;")).first ?? t
        var words = parts.split(separator: " ").map(String.init).filter { !["uh", "um", "like"].contains($0.lowercased()) }
        let said = words.joined(separator: " ")
        guard words.count >= 2, !CMText.smallTalk(said),
              said.range(of: #"^(how are you|how's it going|how is it going|what's up|are you there|can you hear me|hear me)\W*$"#,
                         options: [.regularExpression, .caseInsensitive]) == nil else { return nil }
        words = Array(words.prefix(5))
        var g = words.joined(separator: " ").replacingOccurrences(of: " and ", with: " · ")
        if g.lowercased().hasSuffix(" and") || g.lowercased().hasSuffix(" the") || g.lowercased().hasSuffix(" a") { g = String(g.split(separator: " ").dropLast().joined(separator: " ")) }
        return CMText.short(g.prefix(1).uppercased() + g.dropFirst(), 30)
    }

    private func talk(_ e: HistoryEntry) -> some View {
        let title = store.title(e)
        let name = topics(e)
        let subs = subjects.subjects(for: e.note.url).filter { $0 != SubjectIndex.other }
        return Button { open(e.note.url) } label: {
            Text(name).font(.system(size: 11)).lineLimit(1).truncationMode(.tail).foregroundStyle(Mono.text)
                .padding(.horizontal, 6).frame(maxWidth: .infinity, minHeight: 19, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 4).fill(Mono.raised))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(e.date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))) · \(e.note.timeLabel) · \(e.note.duration)\n\(title)"
              + (subs.isEmpty ? "" : "\n" + subs.joined(separator: " · ")))
        .accessibilityLabel("\(name), \(e.note.timeLabel)")
    }
}
