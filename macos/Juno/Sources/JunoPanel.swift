import SwiftUI

/// The day at a glance: what's open and what's overdue. Top-right of the main window, and in the
/// compact panel. Monochrome; overdue is shown in bold, not colour.
struct DayPill: View {
    @ObservedObject var store = AssistantStore.shared
    var action: () -> Void = {}
    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(Date.now.formatted(.dateTime.weekday(.abbreviated).day()))
                Text("·").foregroundStyle(Mono.faint)
                Text("\(store.pending.count) open")
                if store.overdue.count > 0 {
                    Text("·").foregroundStyle(Mono.faint)
                    Text("\(store.overdue.count) overdue").fontWeight(.bold)
                }
            }
            .font(.system(size: 11.5, weight: .medium)).monospacedDigit()
            .foregroundStyle(Mono.text)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(Mono.raised))
            .overlay(Capsule().strokeBorder(Mono.line))
        }
        .buttonStyle(.plain)
        .help("Your day: open and overdue reminders")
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
