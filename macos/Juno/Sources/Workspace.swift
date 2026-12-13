import AVFoundation
import AppKit
import EventKit
import SwiftUI

// The workspace (v0.8): sections on the left, talk in the middle with the line as the hero, and what Juno is
// working on, has done and needs from you on the right. The line is Juno's identity: the same line speaks,
// listens, becomes the step timeline while she works, and fills as the day's progress.

// MARK: - Left: sections

struct Sidebar: View {
    @EnvironmentObject var ui: UIState
    @EnvironmentObject var web: WebController
    @ObservedObject private var store = AssistantStore.shared
    @ObservedObject private var book = TaskBook.shared

    private var main: [(Tab, String, String)] {
        [(.talk, "waveform", "Talk (⌘1)"), (.day, "checklist", "Day (⌘2)"), (.calendar, "calendar", "Calendar (⌘3)"),
         (.tasks, "list.bullet", "What Juno is doing and what she needs from you"),
         (.journal, "book.closed", "Journal (⌘4)"), (.history, "clock.arrow.circlepath", "History: every conversation in full (⌘5)")]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(main, id: \.0) { tab, symbol, help in
                SidebarRow(title: tab.rawValue, symbol: symbol, selected: ui.tab == tab, help: help,
                           count: tab == .tasks ? book.needsCount + book.runningCount : nil) { ui.tab = tab }
            }
            Rectangle().fill(Mono.line).frame(height: 1).padding(.vertical, 8).padding(.horizontal, 6)
            Text(AssistantName.current.uppercased()).font(.system(size: 9.5, weight: .semibold)).tracking(0.6)
                .foregroundStyle(Mono.faint).padding(.horizontal, 10).padding(.bottom, 2)
            SidebarRow(title: "How \(AssistantName.current) works", symbol: "slider.horizontal.3", selected: ui.tab == .how,
                       help: "Her rules and habits in plain words; change them here or by voice") { ui.tab = .how }
            SidebarRow(title: "Connections", symbol: "point.3.connected.trianglepath.dotted", selected: ui.tab == .connections,
                       help: "Calendar, Reminders, your vault, the microphone and the other things Juno uses") { ui.tab = .connections }
            Spacer()
            RAMMeter().padding(.horizontal, 10).padding(.bottom, 6)
            SidebarRow(title: "Settings", symbol: "gearshape", selected: false, help: "Settings (⌘,)") { AppActions.openSettings(.general) }
                .padding(.bottom, 10)
        }
        .padding(.top, 46).padding(.horizontal, 8)
        .frame(width: 186)
        .frame(maxHeight: .infinity)
        .background(Mono.surface)
        .overlay(alignment: .trailing) { Rectangle().fill(Mono.line).frame(width: 1) }
    }
}

struct SidebarRow: View {
    let title: String
    let symbol: String
    let selected: Bool
    let help: String
    var count: Int? = nil
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol).font(.system(size: 12)).frame(width: 16)
                Text(title).font(.system(size: 12.5, weight: selected ? .semibold : .regular)).lineLimit(1)
                Spacer(minLength: 4)
                if let count, count > 0 { Text("\(count)").font(.system(size: 10.5).monospacedDigit()).foregroundStyle(Mono.muted) }
            }
            .foregroundStyle(selected ? Mono.text : Mono.muted)
            .padding(.horizontal, 10).frame(height: 27)
            .background(RoundedRectangle(cornerRadius: 7).fill(selected ? Mono.sel : (hover ? Mono.hover : .clear)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(help)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - What Juno is doing, from the conversation trace

struct WorkStep: Identifiable, Equatable {
    let id: Int
    let label: String
    let detail: String
}

struct WorkCard: Identifiable, Equatable {
    let id: UUID
    let title: String
    let steps: [WorkStep]
    /// Steps finished; the next one is current while `active`.
    let done: Int
    let active: Bool
    var status: String { active ? (steps.indices.contains(done) ? "\(steps[done].label) · step \(done + 1) of \(steps.count)" : "Answering")
                               : "\(steps.count) steps" }
}

@MainActor
struct WorkModel {
    let web: WebController
    let store: AssistantStore

    /// Two or three words per tool, as on the line.
    static func label(_ tool: String) -> String {
        let t = tool.lowercased()
        let map: [(String, String)] = [
            ("research", "Researched"), ("web_search", "Searched web"), ("read_page", "Read page"), ("extract_page", "Read page"),
            ("open_url", "Opened page"), ("open_source", "Opened source"), ("calendar", "Checked calendar"), ("event", "Updated calendar"),
            ("reminder", "Updated reminders"), ("note", "Wrote note"), ("mail", "Checked mail"), ("message", "Sent message"),
            ("look_at_screen", "Looked at screen"), ("watch_screen", "Watching screen"), ("save_as", "Saved file"),
            ("find_files", "Found files"), ("read_file", "Read file"), ("music", "Music"), ("remember", "Remembered"),
            ("memory", "Recalled notes"), ("open_app", "Opened app"), ("quit_app", "Quit app"), ("volume", "Set volume"),
            ("how_i_work", "Updated rules"),
        ]
        for (k, v) in map where t.contains(k) { return v }
        return tool.split(separator: "_").prefix(2).joined(separator: " ").capitalized
    }

    /// The trace split per turn: each starts at what was heard.
    private var turns: [(title: String, items: [TraceItem])] {
        var out: [(String, [TraceItem])] = []
        for item in web.trace {
            if item.kind == "heard" || out.isEmpty { out.append((item.kind == "heard" ? item.text : "Session", [])) }
            out[out.count - 1].1.append(item)
        }
        return out
    }

    private func card(_ t: (title: String, items: [TraceItem]), active: Bool, id: UUID) -> WorkCard {
        var steps = [WorkStep(id: 0, label: "Understood", detail: t.title)]
        for item in t.items {
            switch item.kind {
            case "call":
                let name = item.tool ?? item.text.split(whereSeparator: { $0 == "(" || $0 == " " || $0 == ":" }).first.map(String.init) ?? item.text
                steps.append(WorkStep(id: steps.count, label: Self.label(name), detail: item.text))
            case "research" where !(steps.last?.label == "Researched"):
                steps.append(WorkStep(id: steps.count, label: "Researched", detail: item.text))
            case "memory" where !(steps.contains { $0.label == "Recalled notes" }):
                steps.append(WorkStep(id: steps.count, label: "Recalled notes", detail: item.text))
            default: break
            }
        }
        steps.append(WorkStep(id: steps.count, label: "Answer", detail: ""))
        let results = t.items.filter { $0.kind == "result" }.count
        let done = active ? min(steps.count - 1, 1 + results) : steps.count
        return WorkCard(id: id, title: t.title.trimmingCharacters(in: .whitespacesAndNewlines), steps: steps, done: done, active: active)
    }

    var working: Bool { web.live && [.thinking, .checking, .working].contains(web.state) }

    /// The current turn while Juno works on it (only turns with real work: a tool or research).
    var current: WorkCard? {
        guard let last = turns.last, let first = last.items.first else { return nil }
        let c = card(last, active: working, id: first.id)
        return working && c.steps.count > 2 ? c : nil
    }

    /// Finished turns that took real work, newest first.
    var done: [WorkCard] {
        let all = turns
        return all.enumerated().compactMap { i, t -> WorkCard? in
            guard let first = t.items.first else { return nil }
            if i == all.count - 1 && working { return nil }
            let c = card(t, active: false, id: first.id)
            return c.steps.count > 2 ? c : nil
        }.reversed().prefix(12).map { $0 }
    }

    /// How many things need the owner: a confirmation, a question, overdue reminders.
    var needs: Int { (web.confirm != nil ? 1 : 0) + (web.choice != nil && web.choice?.answered == nil ? 1 : 0) + (store.overdue.isEmpty ? 0 : 1) }
    var badge: Int { needs + (current == nil ? 0 : 1) }
}

// MARK: - The line as a step timeline

/// Filled points are done, the current one pulses with a glow travelling into it, the line ahead is dimmed.
struct StepLine: View {
    let card: WorkCard
    var labels = true
    var height: CGFloat = 44
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @AppStorage(JunoPalette.key) private var paletteID = JunoPalette.mono.rawValue

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion || !card.active)) { tl in
            Canvas { ctx, size in
                let n = max(2, card.steps.count)
                let y = labels ? size.height * 0.36 : size.height / 2
                let x0: CGFloat = 8, x1 = size.width - 8
                func x(_ i: Int) -> CGFloat { x0 + (x1 - x0) * CGFloat(i) / CGFloat(n - 1) }
                let cur = min(card.done, n - 1)
                let ink = Mono.text
                // v0.15: the line takes the theme's voice ink (Atomic cyan, Grid green); labels stay text colour.
                let line = Color(nsColor: JunoPalette.nsColor(JunoPalette.saved(paletteID)
                    .voiceInk(card.active ? .thinking : .rest, dark: scheme == .dark)))
                // The line ahead, dimmed.
                var ahead = Path(); ahead.move(to: CGPoint(x: x(cur), y: y)); ahead.addLine(to: CGPoint(x: x1, y: y))
                ctx.stroke(ahead, with: .color(line.opacity(0.18)), lineWidth: 1.5)
                // The line behind, bright.
                var behind = Path(); behind.move(to: CGPoint(x: x0, y: y)); behind.addLine(to: CGPoint(x: x(cur), y: y))
                ctx.stroke(behind, with: .color(line.opacity(0.9)), lineWidth: 2)
                // The glow travelling from the last finished step into the current one.
                if card.active && cur > 0 {
                    let t = tl.date.timeIntervalSinceReferenceDate
                    let f = reduceMotion ? 1 : CGFloat((t * 0.7).truncatingRemainder(dividingBy: 1))
                    let gx = x(cur - 1) + (x(cur) - x(cur - 1)) * f
                    let r: CGFloat = 9
                    ctx.fill(Path(ellipseIn: CGRect(x: gx - r, y: y - r, width: 2 * r, height: 2 * r)),
                             with: .radialGradient(Gradient(colors: [line.opacity(0.55), line.opacity(0)]), center: CGPoint(x: gx, y: y), startRadius: 0, endRadius: r))
                }
                for i in 0..<n {
                    let p = CGPoint(x: x(i), y: y)
                    if i < cur || !card.active && i <= cur {
                        ctx.fill(Path(ellipseIn: CGRect(x: p.x - 3.5, y: p.y - 3.5, width: 7, height: 7)), with: .color(line))
                    } else if i == cur && card.active {
                        let pulse = reduceMotion ? 0 : 1.5 * sin(tl.date.timeIntervalSinceReferenceDate * 4)
                        let r = 5.5 + pulse
                        ctx.stroke(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)), with: .color(line), lineWidth: 2)
                    } else {
                        ctx.stroke(Path(ellipseIn: CGRect(x: p.x - 3.5, y: p.y - 3.5, width: 7, height: 7)), with: .color(line.opacity(0.35)), lineWidth: 1.2)
                    }
                    // Labels: 2-3 words under each point; where points are close, only the first, the current
                    // and the last, so they never collide. The end labels align with the ends of the line.
                    let spacing = (x1 - x0) / CGFloat(n - 1)
                    if labels && (spacing >= 84 || i == 0 || i == n - 1 || i == cur) {
                        let s = card.steps.indices.contains(i) ? card.steps[i].label : ""
                        let weight: Font.Weight = i == cur && card.active ? .semibold : .regular
                        let txt = Text(s).font(.system(size: 10.5, weight: weight)).foregroundColor(i <= cur ? ink : ink.opacity(0.4))
                        let anchor: UnitPoint = i == 0 ? .leading : (i == n - 1 ? .trailing : .center)
                        let nearEnd = i != 0 && i != n - 1 && (p.x - x0 < 60 || x1 - p.x < 60)
                        if !nearEnd || i == cur { ctx.draw(txt, at: CGPoint(x: i == 0 ? x0 - 4 : (i == n - 1 ? x1 + 4 : p.x), y: y + 17), anchor: anchor) }
                    }
                }
            }
        }
        .frame(height: height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(card.active ? "Working: \(card.status)" : "Done in \(card.steps.count) steps")
    }
}

// MARK: - Middle: talk, with the line as the hero

struct TalkHome: View {
    @EnvironmentObject var web: WebController
    @EnvironmentObject var prefs: Prefs
    @ObservedObject private var store = AssistantStore.shared
    @AppStorage("junoPresence") private var presence = PresenceForm.line.rawValue
    @Environment(\.junoPalette) private var palette
    /// The "Needs you" panel is on screen and open; otherwise its cards show here under the line.
    var needsShown = false

    private var topic: String {
        if let t = web.trace.last(where: { $0.kind == "heard" })?.text, !t.isEmpty { return t }
        if let t = web.turns.last(where: { $0.speaker == .you })?.text { return t }
        return ""
    }
    private var caption: String {
        guard let r = web.turns.last(where: { $0.speaker == .juno })?.text, !r.isEmpty else { return "" }
        return r.count > 220 ? String(r.prefix(217)).trimmingCharacters(in: .whitespaces) + "…" : r
    }

    @ObservedObject private var sizes = PaneSizes.shared

    /// v0.11 (owner): the conversation history sits under the voice line once there is one; the divider between
    /// them resizes the voice line's area (kept per Mac; double-click for the standard height).
    private var hasHistory: Bool { !web.turnsFor("").isEmpty || !web.pastTalks.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            if let err = web.error {
                Banner(symbol: "exclamationmark.triangle.fill", tint: Mono.warn, text: err) { web.error = nil }
                    .padding(.horizontal, 20).padding(.top, 48)
            }
            if hasHistory {
                visual(docked: true)
                    .padding(.top, web.error == nil ? 30 : 4)
                    .frame(height: sizes.width(.talkVisual))
                    .clipped()
                PaneDivider(direction: .rows, sign: 1, current: { sizes.width(.talkVisual) },
                            update: { sizes.setWidth(.talkVisual, $0) }, onEnd: sizes.save,
                            onDoubleClick: { sizes.resetWidth(.talkVisual) })
                TalkTranscript().frame(maxHeight: .infinity)
            } else {
                Spacer(minLength: 24)
                visual(docked: false)
                Spacer(minLength: 24)
            }
            // With the right panel folded, a confirmation still shows here (questions sit in the history).
            if !needsShown, let card = web.confirm { ConfirmCardView(card: card).padding(.horizontal, 20).padding(.bottom, 8) }
            if !needsShown, !hasHistory, let ch = web.choice { ChoiceCardView(choice: ch).padding(.horizontal, 20).padding(.bottom, 8) }
            JunoReceipt().padding(.horizontal, 20).padding(.bottom, 6)
            JunoControlBar(docked: false, fieldOnly: true)
        }
        .foregroundStyle(Mono.text)
        .animation(.easeInOut(duration: 0.2), value: web.state)
        .animation(.snappy(duration: 0.3), value: hasHistory)
    }

    /// The voice line with its topic, what Juno is doing, and the controls under it.
    @ViewBuilder private func visual(docked: Bool) -> some View {
        let model = WorkModel(web: web, store: store)
        let mutedMic = web.live && web.micMuted && (web.state == .listening || web.state == .hearing)
        VStack(spacing: 0) {
            if docked { Spacer(minLength: 0) }
            if showMark { JunoMark().padding(.bottom, 8) }
            VStack(spacing: 3) {
                Text(palette == .atomic ? (topic.isEmpty ? "Say something, or type below" : topic).uppercased()
                                         : (topic.isEmpty ? "Say something, or type below" : topic))
                    .font(PaletteFont.heading(palette, 14)).tracking(palette == .atomic ? 1.2 : 0)
                    .lineLimit(1).truncationMode(.tail)
                    .foregroundStyle(topic.isEmpty ? Mono.muted : Mono.text)
                Text("\(AssistantName.current) · \(mutedMic ? "mic muted" : (web.live ? web.state.title.lowercased() : (web.engineReady ? "ready" : "getting ready")))"
                     + (model.current.map { " · step \(min($0.done + 1, $0.steps.count)) of \($0.steps.count)" } ?? ""))
                    .font(.system(size: 11)).foregroundStyle(Mono.muted)
                    .contentTransition(.opacity)
            }
            .padding(.horizontal, 40)
            Group {
                if let card = model.current {
                    StepLine(card: card, height: 70).padding(.horizontal, 60)
                        .transition(.opacity)
                } else {
                    PresenceView(meter: web.meter, state: web.live ? (web.paused ? .paused : web.state) : .idle,
                                 form: PresenceForm(rawValue: presence) ?? .line)
                        .frame(height: palette == .atomic ? 96 : 130)
                        .voiceScope()   // v0.16: Atomic's oscilloscope screen
                        .padding(.bottom, palette == .atomic ? 14 : 0)
                        .padding(.horizontal, 50)
                        .contentShape(Rectangle())
                        .onTapGesture { if web.engineReady && web.state != .connecting { web.orbAction() } }
                        .contextMenu { OrbMenuItems() }
                        .help(!web.live ? "Click or press Space to talk" : (web.paused ? "Click to carry on" : "Click to pause"))
                        .transition(.opacity)
                }
            }
            .frame(height: 130)
            .padding(.bottom, -30)   // the line keeps its full swing; the heading and icons sit close under it
            .animation(.easeInOut(duration: 0.35), value: model.current == nil)
            // v0.10 layout C: what Juno is doing, then the controls, right under the line.
            ThinkingPop().frame(height: 20)
            // v0.14: the icons sit a little higher, nearer the line (was 22 + 4 pt below it).
            TalkIconRow().padding(.top, -4).padding(.bottom, docked ? 6 : 14)
            if !docked {
                Text(web.live ? web.state.hint : "Press Space, or click the line.")
                    .font(.system(size: 12.5)).foregroundStyle(Mono.muted)
                    .multilineTextAlignment(.center).lineLimit(3)
                    .frame(maxWidth: 560).padding(.horizontal, 40)
            }
            StatusExtras().padding(.top, docked ? 0 : 8)
            if docked { Spacer(minLength: 0) }
        }
    }

    @AppStorage("junoMark") private var markStyle = 1
    private var showMark: Bool { markStyle > 0 }
}

/// The Talk screen's controls, centred under the voice line. v0.14 (owner, 12 Dec 2026): only three, icons only,
/// black and white: New Talk (plus), mute (the mic) and talk / pause. The rest moved, each still one step away:
/// Juno's voice, interrupt and end are in the toolbar's Talk menu (and the Conversation menu, with their keys);
/// attach is in the type box.
struct TalkIconRow: View {
    @EnvironmentObject var web: WebController
    var body: some View {
        HStack(spacing: 10) {
            TalkRoundButton(symbol: "plus", help: "New Talk (⌘K): clears the screen; this talk stays in History") { web.newConversation() }
                .disabled(!web.live && web.turns.isEmpty && web.pastTalks.isEmpty && web.trace.isEmpty)
                .accessibilityLabel("New Talk")
                .accessibilityHint("Clears the screen and starts a new talk; this one stays in History.")
            TalkRoundButton(symbol: web.micMuted ? "mic.slash.fill" : "mic.fill", on: web.micMuted,
                            help: web.micMuted ? "Unmute (⇧⌘M)" : "Mute (⇧⌘M)") { web.toggleMicMute() }
            TalkRoundButton(symbol: web.live && !web.paused ? "pause.fill" : "play.fill", on: !web.live || web.paused,
                            help: !web.live ? "Talk (Space)" : (web.paused ? "Carry on (Space)" : "Pause (Space)")) { web.orbAction() }
                .disabled(!web.engineReady || web.state == .connecting)
        }
    }
}

/// One of the three centre controls: a round monochrome icon (filled black or white when on).
struct TalkRoundButton: View {
    let symbol: String
    var on = false
    let help: String
    let action: () -> Void
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled

    @Environment(\.junoPalette) private var palette

    var body: some View {
        Button(action: action) {
            switch palette {
            case .mono:
                Image(systemName: symbol)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(on ? Mono.bg : Mono.text)
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(on ? Mono.text : (hover ? Mono.hover : Mono.raised)))
                    .overlay(Circle().strokeBorder(on ? Color.clear : Mono.line))
                    .opacity(enabled ? 1 : 0.4)
                    .contentShape(Circle())
            case .atomic:
                // A chunky console key: square-cornered, a bevel at the bottom; yellow when it's engaged.
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(on ? Mono.accentInk : Mono.text)
                    .frame(width: 40, height: 30)
                    .background(RoundedRectangle(cornerRadius: 4).fill(on ? Mono.accent : (hover ? Mono.hover : Mono.surface)))
                    .overlay(alignment: .bottom) { Rectangle().fill(Color.black.opacity(0.25)).frame(height: 3).clipShape(RoundedRectangle(cornerRadius: 2)).padding(.horizontal, 2) }
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(on ? Mono.accent : Mono.frame, lineWidth: 2))
                    .opacity(enabled ? 1 : 0.4)
                    .contentShape(Rectangle())
            case .grid:
                // A terminal key: [ icon ] in phosphor; filled when engaged.
                HStack(spacing: 5) {
                    Text("[").font(.system(size: 13, weight: .bold, design: .monospaced))
                    Image(systemName: symbol).font(.system(size: 11, weight: .bold))
                    Text("]").font(.system(size: 13, weight: .bold, design: .monospaced))
                }
                .foregroundStyle(on ? Mono.accentInk : Mono.accent)
                .padding(.horizontal, 6).frame(height: 28)
                .background(Rectangle().fill(on ? Mono.accent : (hover ? Mono.hover : Color.clear)))
                .overlay(Rectangle().strokeBorder(Mono.frame, lineWidth: 1))
                .opacity(enabled ? 1 : 0.4)
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// v0.14: the controls that left the centre row, in the Talk toolbar (icons in the menu, words only as labels).
struct TalkMoreMenu: View {
    @EnvironmentObject var web: WebController
    var body: some View {
        Menu {
            Button { web.toggleVoiceMute() } label: {
                Label(web.voiceMuted ? "Unmute \(AssistantName.current)'s voice (⇧⌘V)" : "Mute \(AssistantName.current)'s voice (⇧⌘V)",
                      systemImage: web.voiceMuted ? "speaker.wave.2" : "speaker.slash")
            }
            Button { web.interrupt() } label: { Label("Interrupt (⌘.)", systemImage: "hand.raised") }
                .disabled(web.state != .speaking)
            Button { web.stop() } label: { Label("End the conversation (⌘T or Esc)", systemImage: "xmark") }
                .disabled(!web.live)
            Divider()
            Button { web.pickDraftImage() } label: { Label("Attach an image…", systemImage: "paperclip") }
            Divider()
            Button { PanelLayout.shared.reset() } label: { Label("Reset layout", systemImage: "rectangle.3.group") }
        } label: {
            Image(systemName: web.voiceMuted ? "speaker.slash" : "ellipsis.circle")
        }
        .menuIndicator(.hidden)
        .help(web.voiceMuted ? "Juno's voice is off. Voice, interrupt, end, attach" : "Voice, interrupt, end, attach")
        .accessibilityLabel("Talk options")
    }
}

/// A small monochrome Juno mark above the topic (v0.10 layout C). 1: a dot on the line, 2: the line through a ring,
/// 3: a J on the line; 0 hides it.
struct JunoMark: View {
    @AppStorage("junoMark") private var style = 1
    var size: CGFloat = 18

    var body: some View {
        Canvas { ctx, sz in
            let k = sz.width / 34
            func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * k, y: y * k) }
            let shade = GraphicsContext.Shading.color(Mono.text)
            let stroke = StrokeStyle(lineWidth: 1.7 * k * 1.6, lineCap: .round, lineJoin: .round)
            switch style {
            case 1:
                var l = Path(); l.move(to: p(3, 17)); l.addLine(to: p(31, 17))
                ctx.stroke(l, with: shade, style: stroke)
                ctx.fill(Path(ellipseIn: CGRect(x: (21 - 3.6) * k, y: (17 - 3.6) * k, width: 7.2 * k, height: 7.2 * k)), with: shade)
            case 3:
                var l = Path(); l.move(to: p(3, 26)); l.addLine(to: p(31, 26))
                var j = Path(); j.move(to: p(20, 6)); j.addLine(to: p(20, 19))
                j.addArc(center: p(15, 19), radius: 5 * k, startAngle: .degrees(0), endAngle: .degrees(180), clockwise: false)
                ctx.stroke(l, with: shade, style: stroke); ctx.stroke(j, with: shade, style: stroke)
            default:
                ctx.stroke(Path(ellipseIn: CGRect(x: 6 * k, y: 6 * k, width: 22 * k, height: 22 * k)), with: shade, style: stroke)
                var w = Path(); w.move(to: p(2, 17))
                for (x, y) in [(9.0, 17.0), (11.5, 12.0), (14.5, 22.0), (17.5, 8.0), (20.5, 20.0), (23, 17), (32, 17)] {
                    w.addLine(to: p(x, y))
                }
                ctx.stroke(w, with: shade, style: stroke)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

// MARK: - Thinking: one heading at a time while Juno works; the whole trace is one click away and in the note

/// v0.10 (owner, 9 Dec 2026): no dots and no step limit. One short heading for what Juno is doing now ("Reading your
/// calendar", "Searching the web: Power BI jobs", "Comparing 4 sources"), from the engine's route and tool calls; each
/// fades out as the next fades in, and the last one stays until something new happens. Click it for this turn's
/// full trace (route included); everything is also saved in the session note.
struct ThinkingPop: View {
    @EnvironmentObject var web: WebController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var open = UserDefaults.standard.bool(forKey: "JunoThinkingPopOpen")   // test copies: the pop-up open

    private var busy: Bool { web.live && [.thinking, .checking, .working].contains(web.state) }
    /// This turn's trace (since what was heard), oldest first.
    private var recent: [TraceItem] {
        guard let i = web.trace.lastIndex(where: { $0.kind == "heard" }) else { return [] }
        return Array(web.trace[(i + 1)...])
    }

    var body: some View {
        ZStack {
            if busy, let h = web.heading {
                Button { open.toggle() } label: {
                    Text(h)
                        .font(.system(size: 12)).foregroundStyle(Mono.muted)
                        .lineLimit(1).truncationMode(.tail)
                        .frame(maxWidth: 420)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .id(h)   // a new heading is a new view: the old one fades out as this one fades in
                .transition(.opacity)
                .help("What \(AssistantName.current) is doing. Click for every step; the full trace is saved in this conversation's note.")
                .accessibilityLabel("\(AssistantName.current) is \(h.prefix(1).lowercased() + h.dropFirst())")
            }
        }
        // On the container, so a new heading doesn't close an open pop-up.
        .popover(isPresented: $open, arrowEdge: .bottom) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(recent) { TraceRow(item: $0) }
                }
                .padding(12)
            }
            .frame(width: 360).frame(maxHeight: 420)
            .junoSheet()
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.45), value: web.heading)
        .animation(.easeOut(duration: 0.3), value: busy)
        .onChange(of: busy) { _, b in if !b { open = false } }
        .zIndex(1)
    }
}

// MARK: - Right: working on / done / needs you

struct WorkPanel: View {
    @EnvironmentObject var web: WebController
    @ObservedObject private var store = AssistantStore.shared
    @AppStorage("junoWorkTab") private var tab = 0
    var full = false

    var body: some View {
        let model = WorkModel(web: web, store: store)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 2) {
                ForEach(Array(["Working", "Done", "Needs you", "Day"].enumerated()), id: \.offset) { i, t in
                    let n = i == 2 ? model.needs : (i == 0 ? (model.current == nil ? 0 : 1) : 0)
                    Button { tab = i } label: {
                        Text(n > 0 ? "\(t) \(n)" : t).font(.system(size: 11, weight: tab == i ? .semibold : .regular)).lineLimit(1)
                            .foregroundStyle(tab == i ? Mono.text : Mono.muted)
                            .frame(maxWidth: .infinity).frame(height: 24)
                            .background(RoundedRectangle(cornerRadius: 6).fill(tab == i ? Mono.sel : .clear))
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(RoundedRectangle(cornerRadius: 8).strokeBorder(Mono.line))
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    switch tab {
                    case 0:
                        if let c = model.current { WorkCardView(card: c) } else { empty("Nothing running.") }
                    case 1:
                        if model.done.isEmpty { empty("Nothing finished yet.") }
                        ForEach(model.done) { WorkCardView(card: $0) }
                    case 2:
                        NeedsYouList()
                        if model.needs == 0 { empty("Nothing needs you.") }
                    default:
                        DaySummary()
                    }
                }
                .padding(.bottom, 12)
            }
        }
        .padding(.horizontal, 12).padding(.top, full ? 48 : 46)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Mono.surface)
    }

    private func empty(_ s: String) -> some View {
        Text(s).font(.system(size: 11.5)).foregroundStyle(Mono.muted).padding(.top, 6).fixedSize(horizontal: false, vertical: true)
    }
}

/// The day at a glance (the right panel's Day tab): today's progress as a thin line, then due today, open and
/// overdue, with a quick review of the overdue ones.
struct DaySummary: View {
    @EnvironmentObject var ui: UIState
    @ObservedObject private var store = AssistantStore.shared
    @State private var review = false

    var body: some View {
        let total = store.doneToday + store.dueToday.count
        let f = total == 0 ? 0 : CGFloat(store.doneToday) / CGFloat(total)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(Date.now.formatted(.dateTime.weekday(.wide).day().month(.wide))).font(.system(size: 12, weight: .semibold))
                Spacer()
                Text(total == 0 ? "nothing due" : "\(store.doneToday) of \(total) done").font(.system(size: 10.5)).foregroundStyle(Mono.muted)
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Mono.line).frame(height: 2)
                    Capsule().fill(Mono.text).frame(width: max(f > 0 ? 4 : 0, g.size.width * f), height: 2)
                }
            }
            .frame(height: 2)
            .animation(.easeOut(duration: 0.4), value: f)
            .help("Today's reminders: the line fills as you tick them off")
            row("Due today", store.dueToday.count) { UserDefaults.standard.set(0, forKey: "junoDayPage"); ui.tab = .day }
            row("Open", store.tasks.count) { UserDefaults.standard.set(2, forKey: "junoDayPage"); ui.tab = .day }
            HStack {
                row("Overdue", store.overdue.count) { review = true }
                if !store.overdue.isEmpty {
                    Button("Review") { review = true }.buttonStyle(.plain).font(.system(size: 11, weight: .semibold))
                        .help("Move them to today, tomorrow or next week, mark them done, or let \(AssistantName.current) help")
                        .popover(isPresented: $review, arrowEdge: .leading) { OverdueReview { review = false }.junoSheet() }
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).strokeBorder(Mono.line))
    }

    private func row(_ title: String, _ n: Int, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title).font(.system(size: 11.5)).foregroundStyle(Mono.muted)
                Spacer()
                Text("\(n)").font(.system(size: 11.5, weight: .semibold).monospacedDigit())
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct WorkCardView: View {
    let card: WorkCard
    @State private var open = false
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(card.title).font(.system(size: 12, weight: .semibold)).lineLimit(2)
            StepLine(card: card, labels: false, height: 14)
            Button { open.toggle() } label: {
                HStack(spacing: 4) {
                    Text(card.status).font(.system(size: 10.5)).foregroundStyle(Mono.muted)
                    Image(systemName: open ? "chevron.up" : "chevron.down").font(.system(size: 8)).foregroundStyle(Mono.faint)
                }
            }.buttonStyle(.plain).help("Show each step")
            if open {
                ForEach(card.steps) { s in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Circle().fill(s.id < card.done || !card.active ? Mono.text : Mono.faint).frame(width: 5, height: 5)
                        Text(s.label).font(.system(size: 10.5, weight: .medium))
                        if !s.detail.isEmpty { Text(s.detail).font(.system(size: 10)).foregroundStyle(Mono.muted).lineLimit(2) }
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).strokeBorder(Mono.line))
    }
}

/// Quick answers: a confirmation, a question with options, and overdue reminders.
struct NeedsYouList: View {
    @EnvironmentObject var web: WebController
    @EnvironmentObject var ui: UIState
    @ObservedObject private var store = AssistantStore.shared
    @State private var review = false

    var body: some View {
        if let c = web.confirm {
            need("\(AssistantName.current) wants to \(c.text.prefix(1).lowercased() + c.text.dropFirst())", "Confirm before she does it") {
                quick("Yes", primary: true) { web.answer(true) }
                quick("No") { web.answer(false) }
            }
        }
        if let ch = web.choice, ch.answered == nil {
            need(ch.question, ch.options.count > 3 ? "Pick one" : "") {
                ForEach(Array(ch.options.prefix(4).enumerated()), id: \.offset) { i, o in quick(o, primary: i == 0) { web.choose(i) } }
            }
        }
        if !store.overdue.isEmpty {
            need("\(store.overdue.count) overdue reminders", "Want me to reschedule them?") {
                quick("Reschedule", primary: true) { review = true }
                quick("Review") { UserDefaults.standard.set(2, forKey: "junoDayPage"); ui.tab = .day }
            }
            .popover(isPresented: $review, arrowEdge: .leading) { OverdueReview { review = false }.junoSheet() }
        }
    }

    private func need<B: View>(_ title: String, _ sub: String, @ViewBuilder _ buttons: () -> B) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 12, weight: .semibold)).lineLimit(3)
            if !sub.isEmpty { Text(sub).font(.system(size: 10.5)).foregroundStyle(Mono.muted) }
            HStack(spacing: 6) { buttons() }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).strokeBorder(Mono.line))
    }

    private func quick(_ t: String, primary: Bool = false, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(t).font(.system(size: 11, weight: .medium)).lineLimit(1)
                .foregroundStyle(primary ? Mono.bg : Mono.text)
                .padding(.horizontal, 9).frame(height: 22)
                .background(Capsule().fill(primary ? Mono.text : .clear))
                .overlay(Capsule().strokeBorder(primary ? .clear : Mono.line))
        }.buttonStyle(.plain)
    }
}

/// Tasks on the left: the same three lists, full size.
struct TasksView: View {
    var body: some View {
        ScrollView {
            TasksHome(full: true).padding(.horizontal, 16).padding(.top, 48).padding(.bottom, 16)
                .frame(maxWidth: 640).frame(maxWidth: .infinity)
        }
        .background(Mono.surface)
    }
}

// MARK: - How Juno works: her rules in plain words, editable here or by voice

struct HowSection: Codable, Identifiable, Equatable {
    let id: String
    var title: String
    var text: String
}

@MainActor
final class HowJunoWorks: ObservableObject {
    static let shared = HowJunoWorks()
    @Published private(set) var sections: [HowSection] = []
    static var url: URL { JunoPaths.support("how-juno-works.json") }

    static let defaults: [HowSection] = [
        HowSection(id: "personality", title: "Personality",
                   text: "Honest and critical; gives her own opinion as “My take”. Disagrees with you when the evidence says so, and explains why."),
        HowSection(id: "speaking", title: "When she speaks",
                   text: "Speaks up on her own only when it helps; never interrupts you."),
        HowSection(id: "on_her_own", title: "What she does on her own",
                   text: "Files obvious reminders and events, with Undo. Keeps your journal in Obsidian. Asks before anything big (cloud, deleting, sending)."),
        HowSection(id: "sources", title: "Sources",
                   text: "Prefers official and primary sources; says how sure she is."),
    ]

    private init() { load() }

    func load() {
        if let d = try? Data(contentsOf: Self.url), let s = try? JSONDecoder().decode([HowSection].self, from: d), !s.isEmpty {
            sections = s
        } else {
            sections = Self.defaults
        }
    }

    func set(_ id: String, _ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let i = sections.firstIndex(where: { $0.id == id }) { sections[i].text = t }
        else { sections.append(HowSection(id: id, title: id.replacingOccurrences(of: "_", with: " ").capitalized, text: t)) }
        save()
    }

    func reset() { sections = Self.defaults; save() }

    private func save() {
        try? FileManager.default.createDirectory(at: Self.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(sections) { try? d.write(to: Self.url, options: .atomic) }
    }

    /// Voice: the update_how_i_work tool ("from now on, don't ...").
    func apply(section: String, text: String, add: Bool) -> String {
        let key = sections.first { $0.id == section || $0.title.lowercased() == section.lowercased() }?.id ?? (section.isEmpty ? "other" : section)
        let old = sections.first { $0.id == key }?.text ?? ""
        set(key, add && !old.isEmpty ? old + " " + text : text)
        return sections.first { $0.id == key }?.title ?? key
    }
}

struct HowJunoWorksView: View {
    @ObservedObject private var how = HowJunoWorks.shared
    @ObservedObject private var store = AssistantStore.shared
    @State private var editing: String?
    @State private var draft = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    Text("How \(AssistantName.current) works").font(.system(size: 16, weight: .semibold))
                    Spacer()
                    Text("Change it here, or just tell her: “from now on, …”").font(.system(size: 11)).foregroundStyle(Mono.muted)
                }
                ForEach(how.sections) { s in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(s.title.uppercased()).font(.system(size: 10, weight: .semibold)).tracking(0.6).foregroundStyle(Mono.muted)
                            Spacer()
                            Button(editing == s.id ? "Save" : "Edit") {
                                if editing == s.id { how.set(s.id, draft); editing = nil } else { draft = s.text; editing = s.id }
                            }.buttonStyle(.plain).font(.system(size: 11, weight: .medium))
                        }
                        if editing == s.id {
                            TextEditor(text: $draft).font(.system(size: 12.5)).frame(minHeight: 60)
                                .scrollContentBackground(.hidden)
                                .padding(6).background(RoundedRectangle(cornerRadius: 8).strokeBorder(Mono.line))
                        } else {
                            Text(s.text).font(.system(size: 12.5)).fixedSize(horizontal: false, vertical: true)
                        }
                        if s.id == "speaking" {
                            Text("Morning brief \(store.briefTime) · Wrap-up \(store.wrapupTime)\(store.checkinsOn ? "" : " (off)")")
                                .font(.system(size: 11)).foregroundStyle(Mono.muted)
                        }
                    }
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 10).strokeBorder(Mono.line))
                }
                HStack {
                    Text("These go into every conversation, from the next one on.").font(.system(size: 11)).foregroundStyle(Mono.faint)
                    Spacer()
                    Button("Reset to the defaults") { how.reset() }.buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Mono.muted)
                }
            }
            .padding(.horizontal, 28).padding(.top, 52).padding(.bottom, 24)
            .frame(maxWidth: 680, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .onAppear { how.load() }
    }
}

// MARK: - Connections

struct ConnectionsView: View {
    @State private var tick = 0
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text("Connections").font(.system(size: 16, weight: .semibold)).padding(.bottom, 4)
                row("Calendar", Self.ek(.event), "Events in the Calendar area and the Day panel", settings: "Privacy_Calendars")
                row("Reminders", Self.ek(.reminder), "Tasks, ticking off and moving them", settings: "Privacy_Reminders")
                row("Microphone", Self.mic, "Talking to \(AssistantName.current)", settings: "Privacy_Microphone")
                row("Screen", CGPreflightScreenCaptureAccess() ? "On" : "Off", "Looking at your screen when you ask", settings: "Privacy_ScreenCapture")
                row("Obsidian vault", FileManager.default.fileExists(atPath: Vault.url.path) ? "On" : "Missing", Vault.url.path, open: { Vault.open(Vault.url) })
                row("Web search", "On", "DuckDuckGo, with Bing as the fallback; change it in Settings > Online", open: { AppActions.openSettings(.online) })
                Text("Mail, Messages, Music and Notes ask for permission the first time \(AssistantName.current) uses them.")
                    .font(.system(size: 11)).foregroundStyle(Mono.muted).padding(.top, 6)
            }
            .padding(.horizontal, 28).padding(.top, 52).padding(.bottom, 24)
            .frame(maxWidth: 680, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .id(tick)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in tick += 1 }
    }

    static func ek(_ t: EKEntityType) -> String {
        switch EKEventStore.authorizationStatus(for: t) {
        case .fullAccess: return "On"
        case .writeOnly: return "Add only"
        case .notDetermined: return "Not asked yet"
        default: return "Off"
        }
    }
    static var mic: String {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return "On"
        case .notDetermined: return "Not asked yet"
        default: return "Off"
        }
    }

    private func row(_ name: String, _ status: String, _ what: String, settings: String? = nil, open: (() -> Void)? = nil) -> some View {
        HStack(spacing: 10) {
            Circle().fill(status == "On" ? Mono.text : Mono.faint).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(.system(size: 12.5, weight: .semibold))
                Text(what).font(.system(size: 10.5)).foregroundStyle(Mono.muted).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Text(status).font(.system(size: 11)).foregroundStyle(status == "On" ? Mono.text : Mono.muted)
            if let settings, status != "On" {
                Button("Open") {
                    if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(settings)") { NSWorkspace.shared.open(u) }
                }.controlSize(.small)
            } else if let open {
                Button("Open", action: open).controlSize(.small)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).strokeBorder(Mono.line))
    }
}

// MARK: - RAM meter: a thin line filling with used memory

@MainActor
final class RAMMonitor: ObservableObject {
    static let shared = RAMMonitor()
    @Published private(set) var reading = MemoryReading.now()
    @Published private(set) var pressure = false
    /// v0.14 (owner, 12 Dec 2026): how hard memory is being used, for the meter's colour. From real pressure, not the
    /// percent used: macOS's pressure level (kern.memorystatus_vm_pressure_level: 1 normal, 2 warning, 4 critical),
    /// and swap growing while little memory is free.
    enum Level: String { case normal, tight, heavy }
    @Published private(set) var level: Level = .normal
    private var timer: Timer?
    private var source: DispatchSourceMemoryPressure?
    /// Swap readings of the last minute (time, GB), to see it growing.
    private var swapLog: [(Date, Double)] = []

    private init() {
        // host_statistics64 every 1.5 s: a few microseconds, no heavy API.
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        let src = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        src.setEventHandler { [weak self] in
            let e = src.data
            Task { @MainActor in self?.pressure = e.contains(.warning) || e.contains(.critical); self?.tick() }
        }
        src.resume()
        source = src
        tick()
    }

    private func tick() {
        let r = MemoryReading.now()
        reading = r
        let now = Date()
        swapLog.append((now, r.swapGB))
        swapLog.removeAll { now.timeIntervalSince($0.0) > 60 }
        let swapGrowth = r.swapGB - (swapLog.first?.1 ?? r.swapGB)
        let free = max(0, r.totalGB - r.usedGB)
        let littleFree = free < max(1.0, r.totalGB * 0.08)
        let swapping = swapGrowth > 0.25 && littleFree
        var lvl = 1
        var size = MemoryLayout<Int32>.size
        var v: Int32 = 1
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &v, &size, nil, 0) == 0 { lvl = Int(v) }
        // v0.16 (owner, 12 Dec 2026): also by how full memory is: high from 88% used, extreme from 95%.
        let used = r.usedGB / max(r.totalGB, 1)
        var next: Level = .normal
        if lvl >= 4 || (lvl >= 2 && swapping) || used >= 0.95 { next = .heavy }
        else if lvl >= 2 || swapping || pressure || used >= 0.88 { next = .tight }
        // Screenshots and UI checks: -JunoRAMLevelTest normal|tight|heavy.
        if let t = UserDefaults.standard.string(forKey: "JunoRAMLevelTest"), let forced = Level(rawValue: t) { next = forced }
        if next != level { level = next }
    }

    /// Physical footprint of a process (what Activity Monitor calls Memory), in GB.
    static func footprint(_ pid: pid_t) -> Double {
        var info = rusage_info_v2()
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
        }
        return r == 0 ? Double(info.ri_phys_footprint) / 1e9 : 0
    }
}

struct RAMMeter: View {
    @ObservedObject private var ram = RAMMonitor.shared
    @EnvironmentObject var model: ModelProcess
    @State private var open = false
    /// The panel already says "Memory" in its title.
    var label = true

    /// v0.16 (owner): the bar turns a clear orange when memory use is high and red at the extreme, then back to
    /// normal when it eases. (It was macOS's amber, which read as yellow.)
    private var barColor: Color {
        switch ram.level {
        case .heavy: return Color(nsColor: .systemRed)
        case .tight: return Self.orange
        case .normal: return palette.styled ? Mono.trace : Mono.text.opacity(ram.pressure ? 1 : 0.75)
        }
    }
    static let orange = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(srgbRed: 1, green: 0.45, blue: 0.05, alpha: 1)
                                                           : NSColor(srgbRed: 0.86, green: 0.33, blue: 0, alpha: 1)
    })
    @Environment(\.junoPalette) private var palette
    private var strained: Bool { ram.pressure || ram.level != .normal }

    var body: some View {
        let r = ram.reading
        let f = min(1, r.usedGB / max(r.totalGB, 1))
        Button { open.toggle() } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(label ? "Memory" : String(format: "%.1f / %.0f GB", r.usedGB, r.totalGB))
                        .font(.system(size: 10.5, weight: strained ? .bold : .regular).monospacedDigit())
                    Spacer()
                    if ram.level == .heavy { Text("very high").font(.system(size: 10, weight: .bold)).foregroundStyle(barColor) }
                    else if ram.level == .tight { Text("high use").font(.system(size: 10, weight: .bold)).foregroundStyle(barColor) }
                    else if strained { Text("running low").font(.system(size: 10, weight: .bold)) }
                }
                .foregroundStyle(strained ? Mono.text : Mono.muted)
                Group {
                if palette.styled {
                    // Atomic and Grid: a segmented gauge, the last segments in yellow (Atomic) when nearly full.
                    let n = 24, lit = Int((f * Double(n)).rounded())
                    HStack(spacing: 2) {
                        ForEach(0..<n, id: \.self) { i in
                            Rectangle().fill(i < lit ? (ram.level == .normal && palette == .atomic && i >= n - 5 ? Mono.accent : barColor) : Mono.line)
                        }
                    }
                    .padding(1.5)
                    .frame(height: 10)
                    .overlay(Rectangle().strokeBorder(Mono.frame, lineWidth: 1))
                } else {
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Mono.line).frame(height: strained ? 3 : 2)
                            Capsule().fill(barColor).frame(width: g.size.width * f, height: strained ? 3 : 2)
                        }
                    }
                    .frame(height: 3)
                }
                }
                .animation(.easeOut(duration: 0.6), value: f)
                .animation(.easeOut(duration: 0.4), value: ram.level)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(String(format: "%.1f / %.0f GB in use", r.usedGB, r.totalGB) + (strained ? ". macOS reports memory pressure: closing apps or a smaller brain helps." : ". Click for the breakdown."))
        .accessibilityLabel(String(format: "Memory %.1f of %.0f gigabytes used", r.usedGB, r.totalGB)
                            + (ram.level == .heavy ? ", heavy use" : (ram.level == .tight ? ", running low" : "")))
        .popover(isPresented: $open, arrowEdge: .trailing) { breakdown.padding(14).frame(width: 290).junoSheet() }
    }

    private var breakdown: some View {
        let r = ram.reading
        let engine = model.enginePID.map(RAMMonitor.footprint) ?? 0
        let app = RAMMonitor.footprint(getpid())
        let rest = max(0, r.usedGB - engine - app)
        return VStack(alignment: .leading, spacing: 7) {
            Text(String(format: "%.1f / %.0f GB in use", r.usedGB, r.totalGB)).font(.system(size: 13, weight: .semibold))
            line("\(AssistantName.current) engine (brain and voice)", engine)
            ForEach(model.memoryNotes.suffix(3), id: \.self) { n in
                Text(n).font(.system(size: 10)).foregroundStyle(Mono.muted).lineLimit(2).padding(.leading, 10)
            }
            line("\(AssistantName.current) app", app)
            line("Rest of the Mac", rest)
            if r.swapGB > 0.5 { Text(String(format: "Swap in use: %.1f GB (slower)", r.swapGB)).font(.system(size: 10.5)).foregroundStyle(Mono.muted) }
            if ram.pressure { Text("Memory pressure is high. Closing other apps or choosing a smaller brain in Settings helps.").font(.system(size: 10.5, weight: .semibold)) }
        }
    }

    private func line(_ name: String, _ gb: Double) -> some View {
        HStack {
            Text(name).font(.system(size: 11.5))
            Spacer()
            Text(String(format: "%.1f GB", gb)).font(.system(size: 11.5).monospacedDigit())
        }
    }
}
