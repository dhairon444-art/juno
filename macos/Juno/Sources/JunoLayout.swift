import AppKit
import SwiftUI

// MARK: - Left icon rail

/// Talk, Day, Journal, History; Settings at the bottom. Icons with tooltips, no labels.
struct IconRail: View {
    @EnvironmentObject var ui: UIState
    private let items: [(Tab, String, String)] = [
        (.talk, "waveform", "Talk (⌘1)"), (.day, "checklist", "Day (⌘2)"), (.calendar, "calendar", "Calendar (⌘3)"),
        (.journal, "book.closed", "Journal (⌘4)"), (.history, "clock.arrow.circlepath", "History (⌘5)"),
    ]
    var body: some View {
        VStack(spacing: 6) {
            ForEach(items, id: \.0) { tab, symbol, help in
                RailButton(symbol: symbol, selected: ui.tab == tab, help: help) { ui.tab = tab }
            }
            Spacer()
            RailButton(symbol: "gearshape", selected: false, help: "Settings (⌘,)") { AppActions.openSettings(.general) }
        }
        .padding(.top, 52)   // under the traffic lights
        .padding(.bottom, 14)
        .frame(width: 56)
        .frame(maxHeight: .infinity)
        .background(Mono.surface)
        .overlay(alignment: .trailing) { Rectangle().fill(Mono.line).frame(width: 1) }
    }
}

struct RailButton: View {
    let symbol: String
    let selected: Bool
    let help: String
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? Mono.text : Mono.muted)
                .frame(width: 38, height: 34)
                .background(RoundedRectangle(cornerRadius: 9).fill(selected ? Mono.sel : (hover ? Mono.hover : .clear)))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Talk home

/// Idle and before the first words: the presence large and centred with "Juno · state".
/// Once the conversation has lines, it docks into the control bar.
struct JunoHome: View {
    @EnvironmentObject var web: WebController
    @AppStorage("junoPresence") private var presence = PresenceForm.line.rawValue
    private var form: PresenceForm { PresenceForm(rawValue: presence) ?? .line }
    var body: some View {
        let mutedMic = web.live && web.micMuted && (web.state == .listening || web.state == .hearing)
        VStack(spacing: 18) {
            PresenceView(meter: web.meter, state: web.live ? (web.paused ? .paused : web.state) : .idle, form: form)
                .frame(width: form == .line ? 460 : 220, height: form == .line ? 150 : 220)
                .contentShape(Rectangle())
                .onTapGesture { if web.engineReady && web.state != .connecting { web.orbAction() } }
                .contextMenu { OrbMenuItems() }
                .help(!web.live ? "Click or press Space to talk" : (web.paused ? "Click to carry on" : "Click to pause"))
            HStack(spacing: 6) {
                Text(AssistantName.current).fontWeight(.semibold)
                Text("·").foregroundStyle(Mono.faint)
                Text(mutedMic ? "Mic muted" : (web.live ? web.state.title : (web.engineReady ? "Ready" : "Getting ready…")))
                    .foregroundStyle(Mono.muted)
                    .contentTransition(.opacity)
            }
            .font(.system(size: 15))
            Text(mutedMic ? "Not listening. Type below, or unmute with ⇧⌘M." : (web.live ? web.state.hint : "Press Space, or just click the line."))
                .font(.callout).foregroundStyle(Mono.muted)
                .multilineTextAlignment(.center)
            StatusExtras()
        }
        .foregroundStyle(Mono.text)
        .animation(.easeInOut(duration: 0.2), value: web.state)
    }
}

/// Live Screen, looking, music, research and lag notes (monochrome).
struct StatusExtras: View {
    @EnvironmentObject var web: WebController
    var body: some View {
        VStack(spacing: 6) {
            ScreenWatchBadge()
            if let what = web.looking {
                Label("Looking at \(what)", systemImage: "eye.fill").font(.callout.weight(.semibold))
            }
            if web.musicNote != nil, web.live, !web.paused {
                Label("Music detected; I'll keep talking", systemImage: "music.note").font(.caption)
            }
            if web.voiceMuted && web.live {
                Label("Voice off: captions only (⇧⌘V)", systemImage: "speaker.slash.fill").font(.caption.weight(.medium))
            }
            if let r = web.research { ResearchProgressRow(progress: r) }
            if web.lag >= 0.8 {
                Label(String(format: "Running %.1f s behind", web.lag), systemImage: "tortoise").font(.caption)
            }
        }
        .foregroundStyle(Mono.muted)
    }
}

// MARK: - Bottom control bar

/// One bar: mute mic, the docked line, a type field, attach, mute voice, talk/pause (Space).
struct JunoControlBar: View {
    @EnvironmentObject var web: WebController
    let docked: Bool
    /// Talk screen (v0.10 layout C): the icons sit under the voice line, so the bar keeps only the type box.
    var fieldOnly = false
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            if !fieldOnly {
            MonoIconButton(symbol: web.micMuted ? "mic.slash.fill" : "mic.fill", on: web.micMuted,
                           help: web.micMuted ? "Unmute mic (⇧⌘M)" : "Mute mic (⇧⌘M)") { web.toggleMicMute() }
            if docked {
                PresenceView(meter: web.meter, state: web.live ? (web.paused ? .paused : web.state) : .idle, form: .line, compact: true)
                    .frame(width: 120, height: 28)
                    .contentShape(Rectangle())
                    .onTapGesture { web.orbAction() }
                    .help("\(AssistantName.current): \(web.state.title)")
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
            }
            HStack(spacing: 6) {
                if fieldOnly {
                    // v0.14: attach moved here from the Talk icon row.
                    Button { web.pickDraftImage() } label: {
                        Image(systemName: "paperclip").font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(web.draftImage == nil ? Mono.muted : Mono.text)
                            .frame(width: 18, height: 22).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(web.draftImage == nil ? "Attach an image" : "Image attached: \(web.draftImage!.lastPathComponent)")
                    .accessibilityLabel("Attach an image")
                }
                if let image = web.draftImage {
                    Label(image.lastPathComponent, systemImage: "photo").font(.caption).lineLimit(1)
                        .foregroundStyle(Mono.muted)
                    Button { web.draftImage = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
                        .help("Remove the image")
                }
                TextField(web.micMuted ? "Mic muted. Type to \(AssistantName.current)…" : "Type to \(AssistantName.current)…", text: $text)
                    .textFieldStyle(.plain)
                    .focused($focused)
                    .onSubmit(send)
            }
            .padding(.horizontal, 12).frame(height: 30)
            .background(Capsule().fill(Mono.raised))
            .overlay(Capsule().strokeBorder(focused ? Mono.text.opacity(0.45) : Mono.line))
            .frame(maxWidth: fieldOnly ? 560 : .infinity)
            if !fieldOnly {
            MonoIconButton(symbol: "paperclip", help: "Attach an image") { web.pickDraftImage() }
            MonoIconButton(symbol: web.voiceMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", on: web.voiceMuted,
                           help: web.voiceMuted ? "Unmute voice (⇧⌘V)" : "Mute voice (⇧⌘V)") { web.toggleVoiceMute() }
            if web.state == .speaking {
                MonoIconButton(symbol: "hand.raised.fill", help: "Interrupt (⌘.)") { web.interrupt() }
            }
            if web.live {
                MonoIconButton(symbol: "xmark", help: "End the conversation (Esc)") { web.stop() }
            }
            MonoIconButton(symbol: web.live && !web.paused ? "pause.fill" : "play.fill", on: !web.live || web.paused,
                           help: !web.live ? "Talk (Space)" : (web.paused ? "Carry on (Space)" : "Pause (Space)")) { web.orbAction() }
                .disabled(!web.engineReady || web.state == .connecting)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(Mono.surface)
        .overlay(alignment: .top) { Rectangle().fill(Mono.line).frame(height: 1) }
        .onChange(of: web.micMuted) { _, muted in if muted { focused = true } }
        .animation(.snappy(duration: 0.3), value: docked)
    }

    private func send() {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let image = web.draftImage, web.live {
            web.sendToEngine(["type": "say", "text": t.isEmpty ? "What's in this image?" : t, "image": image.path])
            web.draftImage = nil
        } else {
            web.sayOrStart(t)
        }
        text = ""
    }

}

/// Filed automatically ("Added: …") with Undo for 30 seconds, and short notes ("Noted for your journal").
struct JunoReceipt: View {
    @EnvironmentObject var web: WebController
    var body: some View {
        VStack(spacing: 6) {
            if web.canUndo && !web.autoFiled.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle")
                    Text("Added: " + web.autoFiled.map { "\($0.text) (\($0.destination))" }.joined(separator: "; "))
                        .lineLimit(2)
                    Spacer(minLength: 6)
                    Button("Undo") { web.undoFiling() }
                        .buttonStyle(.plain).fontWeight(.semibold)
                        .padding(.horizontal, 10).padding(.vertical, 3)
                        .background(Capsule().strokeBorder(Mono.text.opacity(0.6)))
                        .help("Remove what was just added")
                }
                .receiptStyle()
            }
            if let r = web.receipt {
                HStack(spacing: 8) { Image(systemName: "text.badge.checkmark"); Text(r); Spacer(minLength: 0) }
                    .receiptStyle()
            }
        }
        .font(.callout)
        .animation(.snappy(duration: 0.25), value: web.receipt)
        .animation(.snappy(duration: 0.25), value: web.canUndo)
    }
}

extension View {
    func receiptStyle() -> some View {
        self.foregroundStyle(Mono.text)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 10).fill(Mono.raised))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Mono.line))
            .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

// MARK: - Day panel

struct DayView: View {
    @EnvironmentObject var web: WebController
    @ObservedObject var store = AssistantStore.shared
    @AppStorage("junoDayPage") private var page = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(Date.now.formatted(.dateTime.weekday(.wide).day().month(.wide)))
                    .font(.title3.weight(.semibold))
                Spacer()
                Picker("", selection: $page) { Text("Today").tag(0); Text("Habits").tag(1); Text("Board").tag(2) }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            .padding(.horizontal, 24).padding(.top, 18).padding(.bottom, 12)
            JunoReceipt().padding(.horizontal, 24)
            switch page {
            case 1: HabitsPage()
            case 2: TaskBoard(embedded: true)
            default: todayPage
            }
        }
        .foregroundStyle(Mono.text)
        .task { await store.reload() }
        .onReceive(NotificationCenter.default.publisher(for: .junoFiled)) { _ in Task { await store.reload() } }
    }

    private var todayPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let kind = store.briefShown {
                    CheckinCard(kind: kind) { store.briefShown = nil }
                }
                if let plan = web.filePlan {
                    FilePlanCard(items: plan, summary: web.filePlanSummary)
                }
                let cal = Calendar.current
                let events = store.events.filter { cal.isDateInToday($0.start) }
                section("Calendar", empty: "Nothing on the calendar today.", count: events.count) {
                    ForEach(events) { e in
                        HStack(spacing: 12) {
                            Text(e.allDay ? "All day" : e.start.formatted(date: .omitted, time: .shortened))
                                .font(.callout.monospacedDigit()).foregroundStyle(Mono.muted)
                                .frame(width: 70, alignment: .leading)
                            Rectangle().fill(Mono.text).frame(width: 2, height: 18)
                            Text(e.title).lineLimit(1)
                            Spacer()
                            Text(e.calendar).font(.caption).foregroundStyle(Mono.faint)
                        }
                    }
                }
                if !store.overdue.isEmpty {
                    section("Overdue", empty: "", count: store.overdue.count) {
                        ForEach(store.overdue) { TaskRow(task: $0) }
                    }
                }
                let today = store.tasks.filter { $0.due.map { cal.isDateInToday($0) } ?? false }
                section("Due today", empty: "Nothing due today.", count: today.count) {
                    ForEach(today) { TaskRow(task: $0) }
                }
                let soon = store.tasks.filter { t in t.due.map { !cal.isDateInToday($0) && $0 > Date() } ?? false }
                    .sorted { $0.due! < $1.due! }.prefix(6)
                if !soon.isEmpty {
                    section("Coming up", empty: "", count: soon.count) {
                        ForEach(Array(soon)) { TaskRow(task: $0) }
                    }
                }
                if let e = store.lastError { Text(e).font(.caption).foregroundStyle(Mono.muted) }
                Text("Synced with Reminders and Calendar.")
                    .font(.caption).foregroundStyle(Mono.faint)
            }
            .padding(24)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder private func section<C: View>(_ title: String, empty: String, count: Int, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(title.uppercased()).font(.caption.weight(.semibold)).tracking(0.6)
                Text("\(count)").font(.caption.monospacedDigit()).foregroundStyle(Mono.faint)
            }
            .foregroundStyle(Mono.muted)
            if count == 0 { Text(empty).font(.callout).foregroundStyle(Mono.faint) } else { content() }
        }
    }
}

/// Habits: streak, this week (Monday to Sunday) and the weekly goal. Managed by voice.
struct HabitsPage: View {
    @EnvironmentObject var web: WebController
    @State private var local: [HabitInfo] = []
    private var habits: [HabitInfo] { web.habits.isEmpty ? local : web.habits }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if habits.isEmpty {
                    Text("No habits yet.").font(.callout.weight(.semibold))
                }
                ForEach(habits) { h in
                    HStack(spacing: 14) {
                        Image(systemName: h.today ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(h.name).font(.body.weight(.medium))
                            Text("\(h.streak)-day streak · goal \(h.perWeek == 7 ? "every day" : "\(h.perWeek)× a week")")
                                .font(.caption).foregroundStyle(Mono.muted)
                        }
                        Spacer()
                        HStack(spacing: 5) {
                            ForEach(Array(["M", "T", "W", "T", "F", "S", "S"].enumerated()), id: \.offset) { i, d in
                                let done = i < h.week.count && h.week[i]
                                VStack(spacing: 3) {
                                    Circle().fill(done ? Mono.text : Color.clear)
                                        .overlay(Circle().strokeBorder(done ? Mono.text : Mono.line, lineWidth: 1.5))
                                        .frame(width: 14, height: 14)
                                    Text(d).font(.system(size: 9)).foregroundStyle(Mono.faint)
                                }
                            }
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("This week: \(h.week.filter { $0 }.count) of \(h.perWeek)")
                    }
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Mono.raised))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Mono.line))
                }
                Text("Say \"track my run three times a week\", \"did my run\" or \"stop tracking my run\". Habits stay in \(AssistantName.current) and go in the daily journal note.")
                    .font(.caption).foregroundStyle(Mono.faint).padding(.top, 6)
            }
            .padding(24)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .onAppear { local = HabitInfo.loadSaved() }
    }
}

extension HabitInfo {
    /// The engine's habits file, read directly when no conversation is open.
    static func loadSaved() -> [HabitInfo] {
        let url = JunoPaths.support("habits.json")
        guard let d = try? Data(contentsOf: url),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let hs = j["habits"] as? [[String: Any]] else { return [] }
        let log = (j["log"] as? [String: [String]]) ?? [:]
        let cal = Calendar(identifier: .iso8601)
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
        let todayD = cal.startOfDay(for: Date())
        func done(_ id: String, _ day: Date) -> Bool { log[f.string(from: day)]?.contains(id) ?? false }
        let weekday = (cal.component(.weekday, from: todayD) + 5) % 7   // Monday = 0
        let monday = cal.date(byAdding: .day, value: -weekday, to: todayD)!
        return hs.map { h in
            let id = (h["id"] as? String) ?? ""
            var d = done(id, todayD) ? todayD : cal.date(byAdding: .day, value: -1, to: todayD)!
            var streak = 0
            while done(id, d) { streak += 1; d = cal.date(byAdding: .day, value: -1, to: d)! }
            let week = (0..<7).map { done(id, cal.date(byAdding: .day, value: $0, to: monday)!) }
            return HabitInfo(["id": id, "name": h["name"] ?? "", "per_week": h["per_week"] ?? 7,
                              "today": done(id, todayD), "streak": streak, "week": week])
        }
    }
}
