import SwiftUI

/// The day at a glance: what's open and what's overdue. Top-right of the main window, and in the
/// compact panel. Monochrome; overdue is shown in bold, not colour.
/// The title-bar day pill: a ring that fills as today's reminders are ticked off ("Mon 7 Dec · 2 of 5 done",
/// opens Day on Today) and a separate quiet overdue badge that opens a quick review.
struct DayPill: View {
    @ObservedObject var store = AssistantStore.shared
    var action: () -> Void = {}
    @State private var review = false

    var body: some View {
        let total = store.doneToday + store.dueToday.count
        HStack(spacing: 6) {
            Button(action: action) {
                HStack(spacing: 6) {
                    ProgressRing(fraction: total == 0 ? 0 : Double(store.doneToday) / Double(total)).frame(width: 14, height: 14)
                    Text(Date.now.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)))
                    Text(total == 0 ? "· nothing due" : "· \(store.doneToday) of \(total) done").foregroundStyle(Mono.muted)
                }
                .pillStyle()
            }
            .buttonStyle(.plain)
            .help(total == 0 ? "Nothing is due today. Click to open your day." :
                  "Today: \(store.doneToday) of \(total) reminders done. The ring fills as you tick them off. Click to open today's list.")
            .accessibilityLabel(total == 0 ? "Today, nothing due" : "Today, \(store.doneToday) of \(total) done")
            if !store.overdue.isEmpty {
                Button { review = true } label: {
                    Text("\(store.overdue.count) overdue").fontWeight(.semibold).pillStyle()
                }
                .buttonStyle(.plain)
                .help("\(store.overdue.count) reminders are past due. Click to review them: move them to today, tomorrow or next week, mark them done, or let \(AssistantName.current) help.")
                .popover(isPresented: $review, arrowEdge: .bottom) { OverdueReview { review = false } }
            }
        }
        .font(.system(size: 11.5, weight: .medium)).monospacedDigit()
        .foregroundStyle(Mono.text)
    }
}

private extension View {
    func pillStyle() -> some View {
        padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(Mono.raised))
            .overlay(Capsule().strokeBorder(Mono.line))
            .contentShape(Capsule())
    }
}

struct ProgressRing: View {
    let fraction: Double
    var body: some View {
        ZStack {
            Circle().stroke(Mono.line, lineWidth: 2.2)
            Circle().trim(from: 0, to: max(0.001, min(1, fraction)))
                .stroke(Mono.text, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .animation(.easeOut(duration: 0.4), value: fraction)
        .accessibilityHidden(true)
    }
}

/// Overdue at a glance: move each to today, tomorrow or next week, mark it done, or do them all at once.
struct OverdueReview: View {
    @ObservedObject var store = AssistantStore.shared
    @EnvironmentObject var web: WebController
    let close: () -> Void
    private let cal = Calendar.current

    private func day(_ offset: Int) -> Date {
        cal.date(bySettingHour: 9, minute: 0, second: 0, of: cal.date(byAdding: .day, value: offset, to: Date())!)!
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(store.overdue.count) overdue").font(.system(size: 13, weight: .semibold))
                Spacer()
                Button("Move all to today") { Task { for t in store.overdue { await store.reschedule(t.id, to: day(0)) } } }
                    .controlSize(.small)
                    .help("Every overdue reminder gets today's date (9 am)")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(store.overdue) { t in
                        HStack(spacing: 8) {
                            Button { Task { await store.complete(t.id) } } label: { Image(systemName: "circle") }
                                .buttonStyle(.plain).help("Mark done (also in Reminders)")
                            VStack(alignment: .leading, spacing: 1) {
                                Text(t.title).font(.system(size: 12)).lineLimit(1)
                                Text("\(t.list) · due \(t.due?.formatted(date: .abbreviated, time: .omitted) ?? "")")
                                    .font(.caption2).foregroundStyle(Mono.muted)
                            }
                            Spacer(minLength: 6)
                            Menu("Move") {
                                Button("Today") { Task { await store.reschedule(t.id, to: day(0)) } }
                                Button("Tomorrow") { Task { await store.reschedule(t.id, to: day(1)) } }
                                Button("Next week") { Task { await store.reschedule(t.id, to: day(7)) } }
                                Button("No date") { Task { await store.reschedule(t.id, to: nil) } }
                            }
                            .menuStyle(.borderlessButton).fixedSize().font(.caption)
                        }
                    }
                }
            }
            .frame(maxHeight: 300)
            Divider()
            Button {
                close()
                web.sayOrStart("Help me sort out my overdue reminders: suggest which to do today, which to move, and which to drop.")
            } label: { Label("Plan them with \(AssistantName.current)", systemImage: "sparkles") }
                .buttonStyle(.plain).font(.caption.weight(.semibold))
                .help("\(AssistantName.current) looks at them with you and suggests a plan; nothing changes until you say so")
        }
        .padding(14)
        .frame(width: 360)
    }
}

/// Juno without the main window: the presence, the last line, the day, and the few controls you need.
/// Shown when the notch island expands, and as the menu bar drop-down on Macs without a notch.
struct JunoCompactPanel: View {
    @EnvironmentObject var web: WebController
    let openJuno: () -> Void
    var onTyping: (Bool) -> Void = { _ in }
    @State private var text = ""
    @FocusState private var focused: Bool

    private var caption: String {
        if let r = web.turns.last(where: { $0.speaker == .juno }) { return r.text }
        return web.live ? web.state.title : "Say something, or type below."
    }

    @ObservedObject private var store = AssistantStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Text(AssistantName.current).fontWeight(.semibold).foregroundStyle(.white)
                Text("·")
                Text(web.live ? (web.micMuted ? "Mic muted" : web.state.title) : "Ready")
                Spacer(minLength: 4)
                Text("\(store.tasks.filter { $0.due.map { Calendar.current.isDateInToday($0) } ?? false }.count) due today · \(store.overdue.count) overdue")
                    .font(.system(size: 10.5)).monospacedDigit()
            }
            .font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.5))
            Text(caption)
                .font(.system(size: 12.5)).foregroundStyle(.white.opacity(0.9))
                .lineSpacing(3).lineLimit(3)
                .frame(maxWidth: .infinity, minHeight: 38, maxHeight: 51, alignment: .topLeading)
                .mask(alignment: .bottom) {
                    LinearGradient(stops: [.init(color: .white, location: 0),
                                           .init(color: .white, location: 0.8),
                                           .init(color: .white.opacity(0.2), location: 1)],
                                   startPoint: .top, endPoint: .bottom)
                }
            HStack(spacing: 10) {
                quietButton(web.micMuted ? "mic.slash" : "mic", help: web.micMuted ? "Unmute mic" : "Mute mic") { web.toggleMicMute() }
                TextField("Type to \(AssistantName.current)", text: $text)
                    .textFieldStyle(.plain).font(.system(size: 12))
                    .focused($focused)
                    .onSubmit { web.sayOrStart(text); text = ""; focused = false }
                    .onChange(of: focused) { _, f in onTyping(f) }
                    .onDisappear { onTyping(false) }
                PresenceView(meter: web.meter, state: web.live ? (web.paused ? .paused : web.state) : .idle, form: .line, compact: true)
                    .frame(width: 38, height: 16).allowsHitTesting(false)
                quietButton("arrow.up.right", help: "Open \(AssistantName.current)", action: openJuno)
                quietButton(web.live && !web.paused ? "pause.fill" : "play.fill",
                            help: web.live ? (web.paused ? "Resume" : "Pause") : "Talk") { web.orbAction() }
            }
            .frame(height: 26)
        }
        .padding(.horizontal, 28).padding(.top, 6).padding(.bottom, 14)
        .foregroundStyle(.white.opacity(0.65))
    }

    private func quietButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12, weight: .medium))
                .frame(width: 22, height: 26).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(help).accessibilityLabel(help)
    }
}

/// A round icon button with a tooltip (no labels, no colour): filled when on.
struct MonoIconButton: View {
    let symbol: String
    var on = false
    let help: String
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(on ? Mono.bg : Mono.text)
                .frame(width: 28, height: 26)
                .background(Capsule().fill(on ? Mono.text : (hover ? Mono.hover : Mono.raised)))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}
