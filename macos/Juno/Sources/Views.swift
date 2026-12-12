import AppKit
import SwiftUI

enum Tab: String, CaseIterable, Identifiable {
    case talk = "Talk", day = "Day", calendar = "Calendar", chat = "Chat", history = "History", journal = "Journal"
    case tasks = "Tasks", how = "How Juno works", connections = "Connections"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .talk: return "waveform"
        case .day: return "checklist"
        case .calendar: return "calendar"
        case .chat: return "text.bubble"
        case .history: return "clock.arrow.circlepath"
        case .journal: return "book.closed"
        case .tasks: return "list.bullet"
        case .how: return "slider.horizontal.3"
        case .connections: return "point.3.connected.trianglepath.dotted"
        }
    }
}

/// Shared between the window, menus and shortcuts.
@MainActor
final class UIState: ObservableObject {
    @Published var tab: Tab = Tab(rawValue: UserDefaults.standard.string(forKey: "JunoInitialTab") ?? "") ?? .talk
    @Published var showOnboarding = false
}

struct ContentView: View {
    @EnvironmentObject var model: ModelProcess
    @EnvironmentObject var web: WebController
    @EnvironmentObject var prefs: Prefs
    @EnvironmentObject var ui: UIState
    @ObservedObject private var layout = PanelLayout.shared
    @ObservedObject private var sizes = PaneSizes.shared

    /// The right column (v0.15.1, owner): no button; on Talk it shows while it holds panels and hides when empty
    /// (drag a panel to the window's right edge, or "Move to the right", to bring it back). On every page while it
    /// holds the sections.
    private var rightVisible: Bool {
        (ui.tab == .talk && !layout.panels(.right).isEmpty) || layout.side(of: .sections) == .right
    }
    /// The left column: the toolbar's sidebar button (⌥⌘T) shows and hides it; remembered; Reset layout shows it.
    private var leftVisible: Bool { layout.leftShown }
    /// v0.14 bottom area: on Talk while it holds a panel (and on every page while it holds the sections).
    private var bottomVisible: Bool {
        !layout.panels(.bottom).isEmpty && (ui.tab == .talk || layout.side(of: .sections) == .bottom)
    }

    var body: some View {
        GeometryReader { g in
        let cols = sizes.columnWidths(total: Double(g.size.width), leftShown: leftVisible, rightShown: rightVisible)
        let bottomH = sizes.bottomHeight(total: Double(g.size.height))
        VStack(spacing: 0) {
        HStack(spacing: 0) {
            // v0.9: panels on both sides; only the voice line in the middle stays put.
            // v0.10.4: both columns resize from the thin line on their inner edge; the middle takes the rest.
            if leftVisible {
                Group {
                    PanelColumn(side: .left).frame(width: cols.left)
                    PaneDivider(direction: .columns, sign: 1, current: { cols.left }, update: { v in
                        sizes.setWidth(.left, min(v, Double(g.size.width) - cols.right - PaneSizes.middleMin))
                    }, onEnd: sizes.save, onDoubleClick: { sizes.resetWidth(.left) })
                }
                .transition(.move(edge: .leading))
            }
            Group {
                switch ui.tab {
                case .talk: talkView
                case .tasks: TasksView()
                case .how: HowJunoWorksView()
                case .connections: ConnectionsView()
                case .day: DayView()
                case .calendar: CalendarView()
                case .chat: chatView
                case .history: HistoryView()
                case .journal: JournalView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // v0.18: a serious problem during a conversation (a model failing, memory critical, a voice fallback).
            .overlay(alignment: .bottom) { if ui.tab == .talk { SeriousTalkCard() } }
            if rightVisible {
                Group {
                    PaneDivider(direction: .columns, sign: -1, current: { cols.right }, update: { v in
                        sizes.setWidth(.right, min(v, Double(g.size.width) - cols.left - PaneSizes.middleMin))
                    }, onEnd: sizes.save, onDoubleClick: { sizes.resetWidth(.right) })
                    PanelColumn(side: .right).frame(width: cols.right)
                }
                .transition(.move(edge: .trailing))
            }
        }
        .frame(maxHeight: .infinity)
        .overlay(alignment: .bottom) {
            // Hidden when empty: drag a panel to the window's bottom edge to bring the area back.
            if !bottomVisible && ui.tab == .talk { BottomDropStrip() }
        }
        .overlay(alignment: .trailing) {
            // Same for the right column: hidden while empty; drag a panel to the window's right edge.
            if !rightVisible && ui.tab == .talk { RightDropStrip() }
        }
        if bottomVisible {
            // v0.14 (owner's pick A): full width under all three columns; the line on top sets its height.
            Group {
                PaneDivider(direction: .rows, sign: -1, current: { bottomH }, update: { v in
                    sizes.setWidth(.bottom, min(v, Double(g.size.height) - PaneSizes.aboveBottomMin))
                }, onEnd: sizes.save, onDoubleClick: { sizes.resetWidth(.bottom) })
                BottomPanelArea(height: bottomH)
            }
            .transition(.move(edge: .bottom))
        }
        }
        }
        .animation(.snappy(duration: 0.25), value: rightVisible)
        .animation(.snappy(duration: 0.25), value: leftVisible)
        .animation(.snappy(duration: 0.25), value: bottomVisible)
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 640, minHeight: 560)
        .background(Mono.bg)
        .foregroundStyle(Mono.text)
        .tint(Mono.text)
        .toolbar { JunoTitleBarItems(talk: ui.tab == .talk) }
        .sheet(isPresented: $ui.showOnboarding) { OnboardingView() }
        // Chat unloads the voice engine (more RAM for a bigger model); Talk brings it back.
        .onChange(of: ui.tab) { _, t in
            if UserDefaults.standard.string(forKey: "JunoDemo") != nil { return }   // screenshots: no engine
            if t == .chat && model.chatModel != prefs.chatModel {
                web.stop()
                model.restart(voice: prefs.voice, persona: prefs.persona, brain: prefs.brain, chat: prefs.chatModel)
            } else if t == .talk && model.chatModel != nil {
                web.stop()
                model.restart(voice: prefs.voice, persona: prefs.persona, brain: prefs.brain)
            }
        }
        .onChange(of: prefs.chatModel) { _, m in
            if ui.tab == .chat { web.stop(); model.restart(voice: prefs.voice, persona: prefs.persona, brain: prefs.brain, chat: m) }
        }
        .onChange(of: prefs.brain) { _, b in
            if model.chatModel == nil { model.restart(voice: prefs.voice, persona: prefs.persona, brain: b) }
        }
    }

    @ViewBuilder var chatView: some View {
        switch model.state {
        case .ready where model.chatModel != nil || UserDefaults.standard.string(forKey: "JunoDemo") != nil: ChatView()
        case .failed(let msg):
            FailedView(message: msg) { model.restart(voice: prefs.voice, persona: prefs.persona, brain: prefs.brain, chat: prefs.chatModel) }
        default: LoadingView()
        }
    }

    @ViewBuilder var talkView: some View {
        switch model.state {
        case .ready:
            // Talk in the middle with the voice line; the panels are in the side columns (ContentView).
            TalkHome(needsShown: layout.showing(.needs, rightVisible: rightVisible))
        case .failed(let msg):
            FailedView(message: msg) { model.restart(voice: prefs.voice, persona: prefs.persona, brain: prefs.brain) }
        default:
            LoadingView()
        }
    }
}

struct LoadingView: View {
    @EnvironmentObject var model: ModelProcess
    @EnvironmentObject var web: WebController

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30)) { ctx in
            let p = model.progress
            let elapsed = ctx.date.timeIntervalSince(p.since)
            // Within a step, move toward the next stop by its own estimate; never claim more than 95% of it.
            let frac = min(1, p.fraction + (p.next - p.fraction) * min(0.95, elapsed / p.estimate))
            let stalled = elapsed > p.estimate * 1.8 + 6
            let total = ctx.date.timeIntervalSince(model.startedAt)
            // The boot screen: the Juno wordmark and the voice line (a dot travels along it while loading).
            VStack(spacing: 0) {
                Spacer()
                Text("Juno")
                    .font(.system(size: 56, weight: .light, design: .default))
                    .tracking(6)
                    .foregroundStyle(Mono.text)
                PresenceView(meter: AudioMeter.still, state: .thinking, form: .line)
                    .frame(width: 360, height: 70)
                    .padding(.top, 18)
                    .accessibilityHidden(true)
                VStack(spacing: 10) {
                    ProgressBar(value: frac).frame(width: 220, height: 2)
                    Text(stalled ? "Still \(p.label.lowercased())… this can take longer when memory is busy."
                                 : "\(p.label)… \(Int(frac * 100))%")
                        .font(.callout).foregroundStyle(Mono.muted)
                        .contentTransition(.numericText())
                    if total > 4, frac > 0.12, frac < 0.98 {
                        let left = max(1, total / frac * (1 - frac))
                        Text("about \(Int(left.rounded())) s left").font(.caption).foregroundStyle(Mono.faint).monospacedDigit()
                    }
                }
                .padding(.top, 22)
                Spacer()
                Label("Everything runs on this Mac.", systemImage: "lock.shield")
                    .font(.callout).foregroundStyle(Mono.muted).padding(.bottom, 28)
            }
            .background(Mono.bg)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(AssistantName.current) is loading: \(p.label), \(Int(frac * 100)) percent")
        }
    }
}

/// A slim progress line in the text colour (monochrome).
struct ProgressBar: View {
    let value: Double
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Mono.line)
                Capsule().fill(Mono.text).frame(width: max(2, g.size.width * value))
            }
        }
    }
}

struct FailedView: View {
    let message: String
    let retry: () -> Void
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 40)).foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text("\(AssistantName.current) couldn't start").font(.title2.weight(.semibold))
            ScrollView {
                Text(message).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: 560, maxHeight: 180)
            .padding(10)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Button("Show Log") { NSWorkspace.shared.open(ModelProcess.logURL) }
                Button("Try Again", action: retry).keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - History

struct LegacyHistoryView: View {
    @EnvironmentObject var model: ModelProcess
    @State private var notes: [SessionNote] = []
    @State private var selection: SessionNote.ID?
    @State private var query = ""

    private var filtered: [SessionNote] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return notes }
        let words = q.split(separator: " ").map(String.init)
        return notes.filter { n in words.allSatisfy { n.searchText.contains($0) } }
    }

    private var groups: [(day: String, notes: [SessionNote])] {
        let cal = Calendar.current
        var out: [(String, [SessionNote])] = []
        for n in filtered {
            let label: String
            if let d = n.date {
                if cal.isDateInToday(d) { label = "Today" }
                else if cal.isDateInYesterday(d) { label = "Yesterday" }
                else { label = d.formatted(.dateTime.weekday(.wide).day().month(.wide).year()) }
            } else { label = "Undated" }
            if out.last?.0 == label { out[out.count - 1].1.append(n) } else { out.append((label, [n])) }
        }
        return out
    }

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search conversations", text: $query)
                        .textFieldStyle(.plain)
                        .accessibilityLabel("Search conversations")
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Clear search")
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding(10)
                List(selection: $selection) {
                    if filtered.isEmpty {
                        ContentUnavailableView(query.isEmpty ? "No conversations yet" : "No matches",
                                               systemImage: query.isEmpty ? "text.bubble" : "magnifyingglass",
                                               description: Text(query.isEmpty ? "Talk to \(AssistantName.current) and your conversations appear here." : "Try other words."))
                    }
                    ForEach(groups, id: \.day) { g in
                        Section(g.day) {
                            ForEach(g.notes) { n in HistoryRow(note: n).tag(n.id) }
                        }
                    }
                }
                .listStyle(.sidebar)
                .amoledList()
            }
            .frame(minWidth: 250, idealWidth: 300, maxWidth: 420)
            Group {
                if let id = selection, let note = notes.first(where: { $0.id == id }) {
                    SessionDetail(note: note)
                } else {
                    ContentUnavailableView("Pick a conversation", systemImage: "text.bubble",
                                           description: Text("Each conversation is also a note in your Obsidian vault."))
                }
            }
            .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
            .surface(.background)
        }
        .onAppear(perform: reload)
        .onChange(of: model.sessionsChanged) { _, _ in reload() }
    }

    private func reload() {
        notes = SessionNote.all()
        if selection == nil { selection = notes.first?.id }
    }
}

struct HistoryRow: View {
    let note: SessionNote
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(note.timeLabel).font(.body.weight(.semibold))
                Spacer()
                Text(note.duration).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Text([note.personality, note.voiceName].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
            if !note.summary.isEmpty {
                Text(note.summary).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}

struct SessionDetail: View {
    @Environment(\.junoTheme) private var theme
    let note: SessionNote
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(note.title).font(.title2.weight(.semibold))
                        Spacer()
                        Button { NSWorkspace.shared.activateFileViewerSelecting([note.url]) } label: {
                            Image(systemName: "folder")
                        }
                        .help("Show the note in Finder").accessibilityLabel("Show in Finder")
                        ViewThatFits {
                            Button { Vault.open(note.url) } label: { Label("Open in Obsidian", systemImage: "arrow.up.forward.app") }
                            Button { Vault.open(note.url) } label: { Image(systemName: "arrow.up.forward.app") }
                                .accessibilityLabel("Open in Obsidian")
                        }
                        .help("Open this conversation in Obsidian")
                    }
                    HStack(spacing: 6) {
                        MetaChip(symbol: "clock", text: "\(note.start)–\(note.end) · \(note.duration)")
                        if !note.personality.isEmpty { MetaChip(symbol: "person.crop.circle", text: note.personality) }
                        MetaChip(symbol: "waveform", text: note.voiceName)
                        if note.status == "in-progress" { MetaChip(symbol: "record.circle", text: "In progress") }
                    }
                }
                if !note.summary.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Summary", systemImage: "text.alignleft").font(.headline)
                        Text(note.summary).textSelection(.enabled)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(theme.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                let lines = note.transcript()
                VStack(alignment: .leading, spacing: 10) {
                    Text("Conversation").font(.headline)
                    if lines.isEmpty {
                        Text("Nothing was said in this session.").foregroundStyle(.secondary)
                    }
                    if !lines.contains(where: { $0.speaker == "You" }) && !lines.isEmpty {
                        Text("Only \(AssistantName.current)'s side was recorded in this session.").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(line.time).font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                                .frame(width: 40, alignment: .trailing)
                            Text(line.speaker).font(.callout.weight(.semibold))
                                .foregroundStyle(line.speaker == "You" ? Color.secondary : theme.accent)
                                .frame(width: 34, alignment: .leading)
                            Text(line.text).textSelection(.enabled)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                if !note.persona.isEmpty {
                    DisclosureGroup("Instructions used") {
                        Text(note.persona).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: 820, alignment: .leading)
        }
        .id(note.id)
    }
}

struct MetaChip: View {
    let symbol: String
    let text: String
    var body: some View {
        Label(text, systemImage: symbol)
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(.quaternary.opacity(0.6), in: Capsule())
    }
}


/// v0.15.2 (owner, 12 Dec 2026): the title bar holds two plain icons, like Finder or Notes. The sidebar button sits
/// next to the window buttons; the Talk menu (the three dots) is in the top-right corner. Neither has a capsule,
/// bezel or "on" fill in any theme: on macOS 26 and later the shared glass background is hidden, and the sidebar
/// button is a plain button (a toggle drew a filled pill while the sidebar was shown).
struct JunoTitleBarItems: ToolbarContent {
    var talk: Bool
    @ObservedObject private var layout = PanelLayout.shared

    var body: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            // v0.15.1 (owner): the sidebar button is for the LEFT column, on every page.
            Button { layout.toggleLeft() } label: { Image(systemName: "sidebar.left") }
                .buttonStyle(.borderless)
                .foregroundStyle(Mono.muted)
                .help(layout.leftShown ? "Hide the sidebar (⌥⌘T)" : "Show the sidebar (⌥⌘T)")
                .accessibilityLabel(layout.leftShown ? "Hide sidebar" : "Show sidebar")
        }
        .plainTitleBarItem()
        // The day summary lives in the right panel's Day tab (owner, 8 Dec), not in the title bar.
        // A flexible space pushes the dots to the trailing edge (.primaryAction is the LEADING edge on macOS).
        if talk {
            if #available(macOS 26.0, *) { ToolbarSpacer(.flexible) }
            ToolbarItem(placement: .automatic) {
                TalkMoreMenu()
                    .menuStyle(.borderlessButton)
                    .foregroundStyle(Mono.muted)
                    .tint(Mono.muted)   // the same grey as the sidebar icon, not the theme's accent
            }
            .plainTitleBarItem()
        }
    }
}

private extension ToolbarContent {
    /// No Liquid Glass capsule behind the item (macOS 26+); earlier systems already draw toolbar icons plain.
    @ToolbarContentBuilder func plainTitleBarItem() -> some ToolbarContent {
        if #available(macOS 26.0, *) { self.sharedBackgroundVisibility(.hidden) } else { self }
    }
}

/// The toolbar's conversation toggle: "Start" when idle, a red "Live" while a conversation is open
/// (orange "Live · Muted" with the mic muted). Same colours as the Island and the menu bar icon.
struct LiveToggle: View {
    @EnvironmentObject var web: WebController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        let connecting = web.state == .connecting
        let tint: Color = web.live ? (web.micMuted ? .orange : .red) : .secondary
        Button { web.toggle() } label: {
            HStack(spacing: 6) {
                if web.live {
                    // A steady dot: a forever-repeating pulse costs ~3% CPU in a window that's always on screen.
                    Circle().fill(tint).frame(width: 8, height: 8)
                } else {
                    Image(systemName: connecting ? "ellipsis" : "mic.fill").font(.caption)
                }
                Text(web.live ? (web.micMuted ? "Live · Muted" : "Live") : (connecting ? "Connecting…" : "Start"))
                    .font(.callout.weight(.semibold))
            }
            .foregroundStyle(web.live ? tint : Color.primary)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(web.live ? tint.opacity(0.15) : Color.secondary.opacity(0.12), in: Capsule())
            .overlay(Capsule().strokeBorder(web.live ? tint.opacity(0.6) : Color.clear))
            .fixedSize()
        }
        .buttonStyle(.plain)
        .disabled(!web.engineReady || connecting)
        .onAppear { pulse = web.live }
        .onChange(of: web.live) { _, l in pulse = l }
        .help(web.live ? "Conversation is live: \(AssistantName.current) is listening\(web.micMuted ? " (mic muted)" : ""). Click to end (Esc, ⌘T)."
                       : "Start a conversation (Space, ⌘T, or ⌃⌥Space from anywhere)")
        .accessibilityLabel(web.live ? "End conversation" : "Start conversation")
        .accessibilityValue(web.live ? (web.micMuted ? "Live, mic muted" : "Live") : "Not live")
    }
}
