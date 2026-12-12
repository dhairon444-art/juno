import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// What Juno is doing right now, as shown by the orb and the state label.
enum TalkState: String {
    case idle, connecting, listening, hearing, thinking, checking, working, speaking, paused

    var title: String {
        switch self {
        case .idle: return "Ready"
        case .connecting: return "Starting…"
        case .listening: return "Listening"
        case .hearing: return "Hearing you"
        case .thinking: return "Thinking"
        case .checking: return "Checking online"
        case .working: return "Working on it"
        case .speaking: return "Speaking"
        case .paused: return "Paused"
        }
    }

    var hint: String {
        switch self {
        case .idle: return "Click the orb or press Space to start."
        case .connecting: return "Getting the microphone ready."
        case .listening: return "Just talk. Pause when you're done."
        case .hearing: return "Pause briefly, or press Space, when you're done."
        case .thinking: return "\(AssistantName.current) is working out a reply."
        case .checking: return "Looking it up. Only the search words leave your Mac."
        case .working: return "Using a tool on your Mac."
        case .speaking: return "Talk any time to interrupt. Click the orb or press Space to pause."
        case .paused: return "Not listening. Click the orb or press Space to carry on."
        }
    }

    var symbol: String {
        switch self {
        case .idle: return "mic"
        case .connecting: return "ellipsis"
        case .listening, .hearing: return "ear"
        case .thinking: return "sparkles"
        case .checking: return "globe"
        case .working: return "wrench.and.screwdriver"
        case .speaking: return "waveform"
        case .paused: return "pause.fill"
        }
    }

    var isLive: Bool { self != .idle && self != .connecting }
}

struct Source: Identifiable, Hashable {
    let title: String
    let url: URL
    var id: URL { url }
    var host: String { url.host?.replacingOccurrences(of: "www.", with: "") ?? url.absoluteString }
}

struct PanelTake: Identifiable, Equatable {
    let id: String
    let name: String
    let emoji: String
    let take: String
}

struct Turn: Identifiable, Equatable {
    enum Speaker { case you, juno }
    let id = UUID()
    let speaker: Speaker
    var text: String
    var sources: [Source] = []
    var files: [URL] = []
    var blocks: [DisplayBlock] = []
    var interrupted = false
    /// The specialist whose lens shaped this reply (Orchestrator), e.g. "🧾 Financial Analyst".
    var lens: String?
    let time = Date()
    /// v0.11: on your line, the work it set off ("Worked for 13s", "Searched the web: …"); on Juno's, a question she asked.
    var work: [WorkRow] = []
    var asked: AskedCard?
}

/// v0.11: an earlier talk in this session, kept above a divider after "+ New talk".
struct PastTalk: Identifiable, Equatable {
    let id = UUID()
    let ended: Date
    let turns: [Turn]
}

/// One line of the Show thinking activity trace.
struct TraceItem: Identifiable, Equatable {
    let id = UUID()
    let kind: String   // heard, reasoning, call, result, research, sources, memory
    var text: String
    let time = Date()
    /// v0.17.1: the tool behind a "call" row ("web_search"); the text itself is plain words.
    var tool: String? = nil
    /// v0.17.1: which generation a "reasoning" row belongs to (the engine resends it whole, cleaned).
    var thoughtID: Int64? = nil
}

struct ResearchProgress: Equatable {
    var step: String
    var text: String
    let started = Date()
}

@MainActor
final class AudioMeter: ObservableObject {
    /// A meter that never changes (for indicators that should hold still).
    static let still = AudioMeter()
    @Published var mic: Double = 0
    @Published var out: Double = 0
    @Published var bands: [Double] = Array(repeating: 0, count: 8)
}

/// A multiple-choice question from Juno (ask_choice): clarifying, picking a plan, or a quiz.
struct ChoicePrompt: Equatable {
    let question: String
    let options: [String]
    let quiz: Bool
    let allowOther: Bool
    var answered: Int?
    var correct: Bool?
    var explanation = ""
}

struct ConfirmCard: Equatable {
    let tool: String
    let text: String
}

/// Owns the hidden WKWebView that runs Juno's audio engine (microphone, playback, WebSocket) and
/// turns its events into observable state for the native Talk screen.
@MainActor
final class WebController: NSObject, ObservableObject, WKUIDelegate, WKNavigationDelegate, WKScriptMessageHandler {
    let webView: WKWebView
    @Published private(set) var live = false
    /// The voice the engine last spoke with or switched to in this conversation (nil until it says).
    @Published private(set) var engineVoice: String?
    @Published private(set) var state: TalkState = .idle
    @Published private(set) var turns: [Turn] = []
    /// v0.11: earlier Talk conversations from this session (newest last), shown above the current one.
    @Published private(set) var pastTalks: [PastTalk] = []
    @Published private(set) var confirm: ConfirmCard?
    @Published private(set) var choice: ChoicePrompt?
    /// Audio levels and bands change ~16 times a second; they live in their own object so only the
    /// orb and the level bars redraw, not every view that watches the conversation.
    let meter = AudioMeter()
    var micLevel: Double { get { meter.mic } set { if meter.mic != newValue { meter.mic = newValue } } }
    var outLevel: Double { get { meter.out } set { if meter.out != newValue { meter.out = newValue } } }
    @Published var error: String?
    @Published private(set) var lag: Double = 0
    @Published private(set) var engineReady = false
    @Published private(set) var activeTool: String?
    @Published private(set) var previewing: String?
    @Published private(set) var online = true
    /// Set while Juno is capturing or reading the screen (visible indicator).
    @Published private(set) var looking: String?
    /// Show thinking: this turn's reasoning text and the session's activity trace.
    @Published private(set) var trace: [TraceItem] = []
    @Published private(set) var research: ResearchProgress?
    /// v0.10: what Juno is doing right now, as one short line under the voice line ("Reading your calendar").
    /// From the engine's route and tool calls; it stays until the next one (no dots) and clears with the turn.
    @Published private(set) var heading: String?
    /// An image picked to send with the next typed message (the icon row and the type box share it).
    @Published var draftImage: URL?
    /// Mute: the mic (nothing captured or transcribed; the session stays open) and Juno's voice
    /// (captions only). Not remembered across launches: Juno always starts unmuted.
    @Published private(set) var micMuted = false
    /// Eight frequency bands (0..1) of the voice being heard or spoken, for the orb.
    var bands: [Double] { get { meter.bands } set { meter.bands = newValue } }
    @Published private(set) var voiceMuted = false
    /// Paused: the mic stops and Juno's speech holds where it is, until resumed (the session stays open).
    @Published private(set) var paused = false
    /// When music was last heard and ignored (the \"I'll keep talking\" note).
    @Published private(set) var musicNote: Date?
    private var autoSay: String?
    private var pendingLens: String?
    /// "Do it": Juno described an action twice without doing it; one tap asks her to act now.
    // MARK: Assistant mode
    /// The plan Juno proposes before filing (one card), and what was filed in this conversation.
    @Published var filePlan: [PlanItem]?
    @Published private(set) var filePlanSummary = ""
    @Published private(set) var filed: [PlanItem] = []
    /// The engine's day snapshot: habits (streak, this week), feelings noted, items filed today.
    @Published private(set) var habits: [HabitInfo] = []
    @Published private(set) var dayNote: String?
    /// The last automatic filing, while it can still be undone.
    @Published private(set) var autoFiled: [PlanItem] = []
    @Published private(set) var canUndo = false
    /// A short receipt ("Noted for your journal", "Tracking: run") shown for a few seconds.
    @Published private(set) var receipt: String?
    func undoFiling() { sendToEngine(["type": "undo_file"]); canUndo = false }
    private var pendingFinalise = false
    /// Wrap-up: write the day's summary into the journal note (now, or as soon as a conversation opens).
    func finaliseDay() { if live { sendToEngine(["type": "day_finalise"]) } else { pendingFinalise = true } }
    private func showReceipt(_ t: String) {
        receipt = t
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in if self?.receipt == t { self?.receipt = nil } }
    }
    var onAssistantMode: (() -> Void)?
    var onCheckin: ((String, String) -> Void)?

    private var pendingMode: String?

    /// Talk <-> Assistant: end the current conversation (if any) and start one in the other mode.
    func switchMode(_ m: String) {
        guard engineReady else { return }
        if live {
            if mode == m { return }
            pendingMode = m
            stop()
        } else {
            start(fresh: m != mode, mode: m)
        }
    }

    func answerPlan(_ yes: Bool, items: [PlanItem]? = nil) {
        let list = (items ?? filePlan ?? []).map(\.dict)
        sendToEngine(["type": "file_answer", "answer": yes ? "yes" : "no", "items": list])
        filePlan = nil
    }

    /// Brain map: which roles answered the last request ("talker", "thinker", "lens", "heavy").
    @Published private(set) var lastPath: Set<String> = []
    @Published private(set) var lastRouteWhy: String?
    private var lastLensAt: Date?
    @Published var doItText: String?
    func doIt() {
        guard let t = doItText else { return }
        doItText = nil
        say(t + " (Do it now: call the tool, don't describe it.)")
    }
    /// Panel mode: each specialist's short take; collapsed to one line once Juno has answered.
    @Published private(set) var panel: [PanelTake] = []
    @Published var panelDone = false
    private var panelTimer: DispatchWorkItem?
    private var stateBeforePause: TalkState = .listening
    private var loadedPort: Int?
    private var statusTimer: Timer?
    private var junoOpen = false
    var onSessionEnded: (() -> Void)?

    override init() {
        let config = WKWebViewConfiguration()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 2, height: 2), configuration: config)
        super.init()
        config.userContentController.add(WeakHandler(self), name: "juno")
        webView.uiDelegate = self
        webView.navigationDelegate = self
        webView.setValue(false, forKey: "drawsBackground")
        webView.setAccessibilityElement(false)
    }

    // MARK: lifecycle

    func load(port: Int, config: [String: Any]) {
        guard port != 0 else { return }  // demo mode: no server
        guard loadedPort != port else { return }
        loadedPort = port
        engineReady = false
        setUserConfig(config)
        webView.load(URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!))
        pollStatus(port: port)
    }

    func unload() {
        loadedPort = nil
        live = false
        state = .idle
        engineReady = false
        statusTimer?.invalidate()
        webView.loadHTMLString("", baseURL: nil)
    }

    func updateConfig(_ config: [String: Any]) {
        setUserConfig(config)
        let json = Self.json(config)
        webView.evaluateJavaScript("window.junoSetConfig && window.junoSetConfig(\(json))")
    }

    private func setUserConfig(_ config: [String: Any]) {
        let ucc = webView.configuration.userContentController
        ucc.removeAllUserScripts()
        ucc.addUserScript(WKUserScript(source: "window.junoConfig = \(Self.json(config));",
                                       injectionTime: .atDocumentStart, forMainFrameOnly: true))
    }

    static func json(_ obj: [String: Any]) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8), as: UTF8.self)
    }

    /// Online/offline as the server sees it (for the fact-check chip), refreshed every 15 s.
    private func pollStatus(port: Int) {
        statusTimer?.invalidate()
        let check = { [weak self] in
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/status")!)
            req.timeoutInterval = 2
            URLSession.shared.dataTask(with: req) { data, _, _ in
                guard let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
                let on = obj["online"] as? Bool ?? true
                Task { @MainActor in self?.online = on }
            }.resume()
        }
        check()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { _ in check() }
    }

    /// Ask the server to pre-warm its KV cache for a new personality (keeps the first reply fast).
    func prime(persona: String) {
        guard let port = loadedPort, !live else { return }
        var c = URLComponents(string: "http://127.0.0.1:\(port)/api/prime")!
        c.queryItems = [URLQueryItem(name: "persona", value: persona)]
        var req = URLRequest(url: c.url!)
        req.httpMethod = "POST"
        req.timeoutInterval = 3
        URLSession.shared.dataTask(with: req).resume()
    }

    // MARK: controls

    private func js(_ s: String) { webView.evaluateJavaScript(s) }
    /// Continuity: the conversation (one note) this window is on, and when it was last active.
    @Published private(set) var currentNote: String?
    private var lastActive = Date.distantPast

    /// Start talking. Within the idle window (Settings > General, default 30 min) this continues the
    /// same conversation and note; `fresh` starts a new one; `resume` continues a given note (History).
    /// "" for Talk, "assistant" for Assistant mode (its own persona, notes folder and filing).
    @Published private(set) var mode = ""
    private var saved: [String: ([Turn], String?, [PlanItem])] = [:]

    /// The lines of one mode's conversation (the live one, or the last one of the other mode).
    func turnsFor(_ m: String) -> [Turn] { m == mode ? turns : (saved[m]?.0 ?? []) }

    func start(resume: String? = nil, fresh: Bool = false, mode: String = "") {
        guard engineReady, !live else { return }
        if mode != self.mode {
            // Talk and Assistant keep their own conversations (lines, note, filed list).
            saved[self.mode] = (turns, currentNote, filed)
            let back = saved[mode]
            turns = back?.0 ?? []
            currentNote = back?.1
            filed = back?.2 ?? []
            filePlan = nil
        }
        self.mode = mode
        let idle = (UserDefaults.standard.object(forKey: "junoNewConversationMinutes") as? Double) ?? 30
        var note = resume
        if note == nil, !fresh, let n = currentNote, Date().timeIntervalSince(lastActive) < idle * 60 { note = n }
        if note == nil || resume != nil { archiveTurns(); turns = [] }
        error = nil
        applyMutes()
        js("window.junoStart && window.junoStart(\(Self.json(["resume": note ?? "", "mode": mode])))")
    }
    /// "New conversation": end this one and start a fresh note.
    /// v0.14 (owner, 12 Dec 2026): New Talk resets the Talk screen. Everything from the previous talk leaves the
    /// screen (transcript, replies and their tables, the thinking trace, the topic map, open cards); the talk itself
    /// stays saved in History and the vault as before (the engine writes the note when it ends). Same window.
    func newConversation() {
        currentNote = nil
        draftImage = nil
        trace = []; heading = nil
        if mode == "" {
            endTurnWork(); turnTask = nil   // finish its task now (the end event must not finish it again empty)
            turns = []
            pastTalks = []   // earlier talks of this session are in History; the screen starts empty
            junoOpen = false
            confirm = nil; choice = nil; research = nil; doItText = nil; filePlan = nil
            TopicMapStore.shared.apply(["reset": true])
        }
        if live {
            stop()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.start(fresh: true) }
        } else if mode != "" {
            archiveTurns()
            turns = []
        }
    }
    /// v0.11: a finished Talk conversation stays readable above the new one (the last five, this session).
    private func archiveTurns() {
        guard mode == "", !turns.isEmpty else { return }
        endTurnWork()
        pastTalks.append(PastTalk(ended: Date(), turns: turns))
        if pastTalks.count > 5 { pastTalks.removeFirst(pastTalks.count - 5) }
    }
    /// Pick an image to send with the next typed message.
    func pickDraftImage() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.image]
        p.allowsMultipleSelection = false
        if p.runModal() == .OK { draftImage = p.url }
    }
    /// A JSON message straight to the engine (e.g. the live screen context).
    func sendToEngine(_ obj: [String: Any]) {
        guard live else { return }
        js("window.junoSend && window.junoSend(\(Self.json(obj)))")
    }
    func setMicMuted(_ on: Bool) { micMuted = on; if on { micLevel = 0 }; applyMutes() }
    func setVoiceMuted(_ on: Bool) { voiceMuted = on; if on { outLevel = 0 }; applyMutes() }
    func toggleMicMute() { setMicMuted(!micMuted) }
    func toggleVoiceMute() { setVoiceMuted(!voiceMuted) }
    private func applyMutes() {
        js("window.junoMuteMic && window.junoMuteMic(\(micMuted)); window.junoMuteVoice && window.junoMuteVoice(\(voiceMuted))")
    }
    /// Show your own message right away (used for image messages, which the engine echoes later).
    func appendLocalUser(_ text: String) {
        junoOpen = false
        turns.append(Turn(speaker: .you, text: text))
    }
    /// A typed turn (works with the mic muted).
    func say(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard live, !t.isEmpty else { return }
        js("window.junoSay && window.junoSay(\(Self.json(["t": t]))['t'])")
    }
    /// A typed turn from anywhere (the island, the menu bar panel): starts a conversation first if needed.
    func sayOrStart(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        if live { say(t) } else { autoSay = t; start() }
    }
    func stop() { js("window.junoStop && window.junoStop()") }
    func toggle() { live ? stop() : start() }
    func setPaused(_ on: Bool) {
        guard live, on != paused else { return }
        js("window.junoPause && window.junoPause(\(on))")
    }
    func togglePause() { setPaused(!paused) }
    /// The orb, Space and ⌃⌥Space: start, then pause and resume. Ending is Esc or the menu.
    func orbAction() { live ? togglePause() : start() }
    func endTurn() { js("window.junoEndTurn && window.junoEndTurn()") }
    func interrupt() { js("window.junoInterrupt && window.junoInterrupt()") }
    /// Pick option i (0-based), or give a free answer with i = -1.
    func choose(_ i: Int, text: String? = nil) {
        guard let c = choice, c.answered == nil else { return }
        let t = text ?? (c.options.indices.contains(i) ? c.options[i] : "")
        js("window.junoChoice && window.junoChoice(\(i), \(Self.json(["t": t]))['t'])")
    }
    func answer(_ yes: Bool) {
        js("window.junoConfirm && window.junoConfirm('\(yes ? "yes" : "no")')")
        confirm = nil
    }
    func preview(_ voice: String) {
        if previewing == voice { js("window.junoStopPreview && window.junoStopPreview()"); return }
        js("window.junoPreview && window.junoPreview('\(voice)')")
    }

    /// Space: start; while you talk, end your turn; while Juno talks, interrupt her.
    func primaryAction() { orbAction() }

    // MARK: WKUIDelegate – microphone for our own local page only
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        let local = (origin.host == "127.0.0.1" || origin.host == "localhost") && type == .microphone
        decisionHandler(local ? .grant : .deny)
    }

    // MARK: WKNavigationDelegate – keep the engine on the local page
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { return decisionHandler(.cancel) }
        if url.scheme == "about" || url.host == "127.0.0.1" {
            decisionHandler(.allow)
        } else {
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel)
        }
    }

    // MARK: events from the engine
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        switch type {
        case "ready":
            engineReady = true
            applyMutes()
            // Test hook (launch argument only): -JunoAutoSay "text" starts talking and types one turn.
            if autoSay == nil, let t = UserDefaults.standard.string(forKey: "JunoAutoSay"), !t.isEmpty {
                autoSay = t
                setMicMuted(true)   // typed test turn only: never pick up the room
                let m = UserDefaults.standard.string(forKey: "JunoAutoMode") ?? ""
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.start(fresh: true, mode: m) }
            }
        case "levels":
            micLevel = body["mic"] as? Double ?? 0
            outLevel = body["out"] as? Double ?? 0
            if let b = body["bands"] as? [Double], b.count == 8 { bands = b }
        case "state":
            handleState(body["state"] as? String ?? "")
        case "you":
            lastActive = Date()
            junoOpen = false
            let answering = choice != nil && choice?.answered == nil
            if choice?.answered != nil { choice = nil }  // the card stays until the next thing you say
            research = nil
            turns.append(Turn(speaker: .you, text: body["text"] as? String ?? ""))
            beginTurnWork(body["text"] as? String ?? "", continuing: answering || confirm != nil)
        case "juno":
            lastActive = Date()
            appendJuno(body["text"] as? String ?? "")
        case "interrupted":
            if junoOpen, let i = turns.lastIndex(where: { $0.speaker == .juno }) { turns[i].interrupted = true }
            junoOpen = false
        case "error":
            error = body["message"] as? String
        case "lag":
            lag = body["seconds"] as? Double ?? 0
        case "preview":
            let playing = body["playing"] as? Bool ?? false
            previewing = playing ? body["voice"] as? String : nil
        case "event":
            handleEvent(body)
        default:
            break
        }
    }

    private func handleState(_ s: String) {
        switch s {
        case "connecting": state = .connecting
        case "live":
            live = true; paused = false; state = .listening
            if pendingFinalise { pendingFinalise = false; DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.finaliseDay() } }
            if let t = autoSay, !t.isEmpty {
                autoSay = ""
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.say(t) }
                if UserDefaults.standard.bool(forKey: "JunoAutoPause") {   // test hook: pause mid-reply, then resume
                    DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in self?.setPaused(true) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 17) { [weak self] in self?.setPaused(false) }
                }
            }
        case "paused":
            if !paused { stateBeforePause = state }
            paused = true
            state = .paused
            micLevel = 0; outLevel = 0
            scheduleTurnEnd()   // v0.19: paused after a quiet turn: its "Working" timer stops
        case "resumed":
            paused = false
            state = stateBeforePause == .paused ? .listening : stateBeforePause
        case "ended", "idle":
            endTurnWork()
            let was = live
            live = false
            if let m = pendingMode {
                // Switching between Talk and Assistant: start the other one once this has closed.
                pendingMode = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.start(fresh: true, mode: m) }
            }
            paused = false
            state = .idle
            confirm = nil
            activeTool = nil
            research = nil
            junoOpen = false
            micLevel = 0; outLevel = 0
            if was { onSessionEnded?() }
        default:
            if let t = TalkState(rawValue: s) {
                if paused {
                    stateBeforePause = t   // shown again on resume
                    if t == .listening { scheduleTurnEnd() }   // v0.19: a turn that ends while paused still ends its work
                    return
                }
                state = t
                if t == .listening || t == .hearing { junoOpen = false; heading = nil }
                if t == .listening { scheduleTurnEnd() }
            }
        }
    }

    private func appendJuno(_ piece: String) {
        if junoOpen, let i = turns.lastIndex(where: { $0.speaker == .juno }) {
            turns[i].text += piece
        } else {
            var t = Turn(speaker: .juno, text: piece)
            t.lens = pendingLens
            pendingLens = nil
            turns.append(t)
            junoOpen = true
        }
    }

    private func currentJunoIndex() -> Int {
        if junoOpen, let i = turns.lastIndex(where: { $0.speaker == .juno }) { return i }
        turns.append(Turn(speaker: .juno, text: ""))
        junoOpen = true
        return turns.count - 1
    }

    private func handleEvent(_ e: [String: Any]) {
        switch e["t"] as? String {
        case "spoke", "voice":
            // v0.10.1: the voice the engine really spoke with (or switched to), for Settings > Voice.
            if let v = e["voice"] as? String, !v.isEmpty { engineVoice = v }
        case "panel":
            if panelDone { panel = []; panelDone = false }
            panel.append(PanelTake(id: (e["id"] as? String) ?? UUID().uuidString, name: (e["name"] as? String) ?? "",
                                   emoji: (e["emoji"] as? String) ?? "", take: (e["take"] as? String) ?? ""))
            panelTimer?.cancel()
            let w = DispatchWorkItem { [weak self] in self?.panelDone = true }
            panelTimer = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: w)
        case "lens":
            let label = [(e["emoji"] as? String) ?? "", (e["name"] as? String) ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
            if (e["ask"] as? Bool) != true { pendingLens = label }
            lastLensAt = Date()
            lastPath.insert("lens")
        case "file_plan":
            filePlan = ((e["items"] as? [[String: Any]]) ?? []).map(PlanItem.init)
            filePlanSummary = (e["summary"] as? String) ?? ""
            // Test hook (launch argument only): -JunoAutoFileAfter <seconds> presses File on the card.
            let after = UserDefaults.standard.double(forKey: "JunoAutoFileAfter")
            if after > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + after) { [weak self] in
                    if self?.filePlan != nil { self?.answerPlan(true) }
                }
            }
        case "file_done":
            filePlan = nil
            let items = ((e["filed"] as? [[String: Any]]) ?? []).map(PlanItem.init)
            filed += items
            filedWork(items.filter { $0.ok == true })
            if (e["auto"] as? Bool) == true {
                autoFiled = items.filter { $0.ok == true }
                canUndo = (e["undo"] as? Bool) ?? false
                let stamp = autoFiled
                DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
                    if self?.autoFiled == stamp { self?.canUndo = false }
                }
            }
            NotificationCenter.default.post(name: .junoFiled, object: nil)
        case "day":
            habits = ((e["habits"] as? [[String: Any]]) ?? []).map(HabitInfo.init)
            dayNote = e["note"] as? String
        case "noted":
            showReceipt((e["text"] as? String) ?? "Noted for your journal")
        case "habit":
            let n = (e["name"] as? String) ?? ""
            switch e["action"] as? String {
            case "add": showReceipt("Tracking: \(n)")
            case "stop": showReceipt("Stopped tracking: \(n)")
            default: showReceipt("Done today: \(n)")
            }
        case "undone":
            autoFiled = []; canUndo = false
            showReceipt("Undone: removed \((e["count"] as? Int) ?? 0) item(s)")
            NotificationCenter.default.post(name: .junoFiled, object: nil)
        case "voice_fallback":
            // v0.18: the chosen voice didn't load and the engine uses the standard one (a serious notification).
            NoticeStore.shared.voiceFallback(voice: (e["voice"] as? String) ?? "The chosen voice", reason: (e["reason"] as? String) ?? "it didn't load")
        case "checkin":
            if let k = e["kind"] as? String, let t = e["time"] as? String { onCheckin?(k, t) }
        case "assistant_mode":
            onAssistantMode?()
        case "cloud":
            // A reply from the cloud heavy brain: badge it like a lens chip.
            pendingLens = "\((e["name"] as? String) ?? "Cloud") (cloud)"
        case "brain":
            // The path the last request took (Settings > Brain map lights it up).
            let who = (e["who"] as? String) ?? "talker"
            var path: Set<String> = [who]
            if let t = lastLensAt, Date().timeIntervalSince(t) < 8 { path.insert("lens") }
            lastPath = path
            lastRouteWhy = e["why"] as? String
        case "doit":
            doItText = e["text"] as? String
        case "note":
            currentNote = e["path"] as? String
            lastActive = Date()
        case "new_topic":
            newConversation()
        case "music":
            let now = Date()
            musicNote = now
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                if self?.musicNote == now { self?.musicNote = nil }
            }
        case "tool":
            activeTool = (e["phase"] as? String) == "start" ? e["name"] as? String : nil
            toolWork(e)
            if let n = e["name"] as? String, n == "look_at_screen" || n == "look_at_image" {
                looking = (e["phase"] as? String) == "start" ? (n == "look_at_screen" ? "your screen" : "the image") : nil
            }
        case "looking":
            if let app = e["app"] as? String, !app.isEmpty, looking == "your screen" { looking = "your screen (\(app))" }
        case "confirm":
            confirm = ConfirmCard(tool: e["tool"] as? String ?? "", text: e["text"] as? String ?? "")
            askWork(JTQuestion(text: "\(AssistantName.current) wants to " + (e["text"] as? String ?? "").replacingOccurrences(of: "I'm about to ", with: ""),
                               options: ["Yes", "No"], recommended: 0, confirm: true))
        case "confirm_done":
            confirm = nil
            if let a = e["answer"] as? String, a == "yes" || a == "no" { answerWork(a == "yes" ? "Yes" : "No", how: "by voice", confirm: true) }
        case "choice":
            choice = ChoicePrompt(question: e["question"] as? String ?? "", options: e["options"] as? [String] ?? [],
                                  quiz: e["quiz"] as? Bool ?? false, allowOther: e["allow_other"] as? Bool ?? false)
            let rec = e["recommended"] as? Int ?? -1
            askWork(JTQuestion(text: choice!.question, options: choice!.options,
                               recommended: choice!.options.indices.contains(rec) ? rec : nil))
        case "choice_done":
            let i = e["index"] as? Int ?? -1
            let chosen = (e["chosen"] as? String) ?? (choice.flatMap { c in c.options.indices.contains(i) ? c.options[i] : nil } ?? "")
            if !chosen.isEmpty { answerWork(chosen, how: answerHow ?? "by voice", confirm: false) }
            answerHow = nil
            if i < 0 && chosen.isEmpty && choice?.allowOther != true { choice = nil }
            else {
                choice?.answered = i
                choice?.correct = e["correct"] as? Bool
                choice?.explanation = e["explanation"] as? String ?? ""
            }
        case "research":
            let step = e["step"] as? String ?? ""
            let text = e["text"] as? String ?? ""
            if step != "done", !text.isEmpty { workStep(text) }
            if step == "done" { research = nil } else if research == nil { research = ResearchProgress(step: step, text: text) }
            else { research?.step = step; research?.text = text }
        case "thought":
            let t = e["text"] as? String ?? ""
            let id = (e["id"] as? NSNumber)?.int64Value
            if e["replace"] as? Bool == true {
                // v0.17.1: the engine sends the reasoning so far, cleaned of tags and drafted tool calls.
                if let last = trace.last, last.kind == "reasoning", last.thoughtID == id { trace[trace.count - 1].text = t }
                else if !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { appendTrace("reasoning", t, thoughtID: id) }
            } else if let last = trace.last, last.kind == "reasoning" { trace[trace.count - 1].text += t }
            else if !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { appendTrace("reasoning", t) }
        case "trace":
            if (e["kind"] as? String) == "route", let t = e["text"] as? String, t.hasPrefix("Thinker") || t.contains("thinker wakes") {
                thinkerWork(t)
            }
            // v0.17.1 (owner, 12 Dec): the thinking shows thoughts, not commands. Engine notes (route, detector,
            // guards, settings) stay in the session note's Engine log and never reach the pop-up or Thinking log.
            if e["engine"] as? Bool != true {
                appendTrace(e["kind"] as? String ?? "", e["text"] as? String ?? "", tool: e["tool"] as? String)
            }
        case "heading":
            if let t = e["text"] as? String, !t.isEmpty { heading = t }
        case "topicmap":
            TopicMapStore.shared.apply(e)   // v0.12
        case "sources":
            let items = (e["items"] as? [[String: Any]] ?? []).compactMap { d -> Source? in
                guard let u = URL(string: d["url"] as? String ?? ""), u.scheme?.hasPrefix("http") == true else { return nil }
                return Source(title: d["title"] as? String ?? u.host ?? "", url: u)
            }
            let i = currentJunoIndex()
            turns[i].sources = items
            sourcesWork(items)
        case "display":
            let i = currentJunoIndex()
            turns[i].blocks.append(DisplayBlock(kind: e["kind"] as? String ?? "markdown", body: e["body"] as? String ?? ""))
        case "file":
            if let p = e["path"] as? String {
                let i = currentJunoIndex()
                turns[i].files.append(URL(fileURLWithPath: p))
            }
        default:
            break
        }
    }

    private func appendTrace(_ kind: String, _ text: String, tool: String? = nil, thoughtID: Int64? = nil) {
        trace.append(TraceItem(kind: kind, text: text, tool: tool, thoughtID: thoughtID))
        if trace.count > 200 { trace.removeFirst(trace.count - 200) }
    }

    func clearTrace() { trace = [] }

    // MARK: v0.11 tasks: what Juno really does becomes numbered tasks and compact transcript rows

    /// How the open question was just answered here ("on this Mac", "typed"); nil means by voice.
    var answerHow: String?
    private var turnStarted = Date()
    private var turnHeard = ""
    private var turnTask: Int?
    private var askTask: Int?
    private var turnEndCheck: DispatchWorkItem?

    private var lastYou: Int? { turns.lastIndex(where: { $0.speaker == .you }) }

    private func beginTurnWork(_ text: String, continuing: Bool) {
        if continuing && turnTask != nil { return }   // an answer to her question carries on the same task
        endTurnWork()
        turnStarted = Date(); turnHeard = text; turnTask = nil
    }

    /// The task for this turn, opened at its first real work.
    private func ensureTurnTask(kind: String) -> Int {
        if let id = turnTask, TaskBook.shared.tasks.contains(where: { $0.id == id }) {
            if TaskBook.shared.tasks.first(where: { $0.id == id })?.status == .closed { TaskBook.shared.setStatus(id, .progress) }
            return id
        }
        let id = TaskBook.shared.open(turnHeard.isEmpty ? "Working" : turnHeard, kind: kind)
        turnTask = id
        return id
    }

    /// The "Worked for …" row on your line, and a step in it.
    private func workStep(_ text: String) {
        guard let y = lastYou else { return }
        if let id = turnTask { TaskBook.shared.step(id, text) }
        let line = "\(TaskTime.span(Date().timeIntervalSince(turnStarted)))  \(text)"
        if let r = turns[y].work.firstIndex(where: { $0.kind == .worked }) {
            if turns[y].work[r].lines.last?.hasSuffix(text) != true { turns[y].work[r].lines.append(line) }
            turns[y].work[r].end = nil
            // v0.19: a step after the turn ended (the thinker waking in the background) must not leave "Working"
            // counting: it ends again once things stay quiet.
            if turnIsQuiet { scheduleTurnEnd() }
        } else {
            var w = WorkRow(kind: .worked, title: "Worked")
            w.start = turnStarted
            w.lines = [line]
            turns[y].work.insert(w, at: 0)
            if turnIsQuiet { scheduleTurnEnd() }
        }
    }

    /// Nothing is being said or worked on: listening, idle, or paused with listening underneath.
    private var turnIsQuiet: Bool {
        let s = state == .paused ? stateBeforePause : state
        return (s == .listening || s == .idle || s == .paused) && activeTool == nil
    }

    private static func argText(_ a: [String: Any], _ keys: [String]) -> String {
        for k in keys { if let v = a[k] { let s = "\(v)".trimmingCharacters(in: .whitespacesAndNewlines); if !s.isEmpty { return s } } }
        return ""
    }

    private func toolWork(_ e: [String: Any]) {
        guard let name = e["name"] as? String, name != "ask_choice" else { return }
        let args = e["args"] as? [String: Any] ?? [:]
        let label = WorkModel.label(name)
        let key = Self.argText(args, ["query", "question", "title", "url", "urls", "app", "name", "text"])
        let kind = ["web_search", "research", "read_page", "web_search_and_open"].contains(name) ? "web" : "talk"
        if (e["phase"] as? String) == "start" {
            _ = ensureTurnTask(kind: kind)
            workStep(key.isEmpty ? label : "\(label): \(key)")
            guard let y = lastYou else { return }
            switch name {
            case "web_search", "web_search_and_open":
                turns[y].work.append(WorkRow(kind: .web, title: "Searched the web", detail: key, tool: name))
            case "research":
                turns[y].work.append(WorkRow(kind: .web, title: "Researched", detail: key, tool: name))
            case "read_page", "extract_page", "open_url":
                turns[y].work.append(WorkRow(kind: .web, title: name == "open_url" ? "Opened" : "Read", detail: key, tool: name))
            default: break
            }
            return
        }
        // The end of a tool call: its result, and the things it made.
        let ok = e["ok"] as? Bool ?? false
        let summary = (e["summary"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !ok { workStep("\(label) failed: \(summary.prefix(120))"); return }
        guard let y = lastYou else { return }
        if let r = turns[y].work.lastIndex(where: { $0.tool == name && $0.end == nil && $0.kind == .web }) {
            turns[y].work[r].end = Date()
            if !summary.isEmpty, turns[y].work[r].lines.isEmpty { turns[y].work[r].lines = [summary] }
        }
        let due = Self.argText(args, ["due", "start", "when"])
        let dueText = Self.dueText(due)
        switch name {
        case "add_reminder":
            let title = Self.argText(args, ["title"])
            var row = WorkRow(kind: .reminder, title: "Added to Reminders", detail: title + (dueText.isEmpty ? "" : " · \(dueText)"), tool: name)
            let id = TaskBook.shared.open(title, kind: "reminder", status: .waiting, step: "Added to Reminders" + (dueText.isEmpty ? "" : ", due \(dueText)"))
            TaskBook.shared.update(id) { $0.due = Self.parseDue(due) }
            row.lines = ["Task #\(id)"] + (Self.argText(args, ["list"]).isEmpty ? [] : ["List: \(Self.argText(args, ["list"]))"])
            turns[y].work.append(row)
            Task { await AssistantStore.shared.reload() }
        case "create_event":
            let title = Self.argText(args, ["title"])
            turns[y].work.append(WorkRow(kind: .event, title: "Added to Calendar", detail: title + (dueText.isEmpty ? "" : " · \(dueText)"), tool: name))
        case "save_as":
            turns[y].work.append(WorkRow(kind: .file, title: "Saved", detail: Self.argText(args, ["title", "format"]), tool: name))
        case "complete_reminder":
            turns[y].work.append(WorkRow(kind: .reminder, title: "Ticked off", detail: summary, tool: name))
        default: break
        }
    }

    private static func parseDue(_ s: String) -> Date? {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        for fmt in ["yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd"] {
            f.dateFormat = fmt
            if let d = f.date(from: String(s.prefix(fmt.count - 2))) ?? f.date(from: s) { return d }
        }
        return nil
    }
    private static func dueText(_ s: String) -> String {
        guard let d = parseDue(s) else { return s }
        let time = d.formatted(.dateTime.hour().minute()).lowercased().replacingOccurrences(of: ":00", with: "")
        if Calendar.current.isDateInToday(d) { return s.count > 10 ? "today \(time)" : "today" }
        if Calendar.current.isDateInTomorrow(d) { return s.count > 10 ? "tomorrow \(time)" : "tomorrow" }
        return d.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)) + (s.count > 10 ? " \(time)" : "")
    }

    private func sourcesWork(_ items: [Source]) {
        guard let y = lastYou, let r = turns[y].work.lastIndex(where: { $0.kind == .web }) else { return }
        turns[y].work[r].lines = items.map { "\($0.host): \($0.title)" }
    }

    private func thinkerWork(_ text: String) {
        let id = ensureTurnTask(kind: "thinker")
        TaskBook.shared.update(id) { if $0.kind == "talk" { $0.kind = "thinker" } }
        workStep(text.hasPrefix("Thinker") ? "The thinker took this" : "The talker answered; the thinker keeps working")
    }

    private func askWork(_ q: JTQuestion) {
        let id: Int
        if let t = turnTask, TaskBook.shared.tasks.first(where: { $0.id == t })?.status != .closed {
            id = t
        } else {
            id = TaskBook.shared.open(q.text, kind: q.confirm ? "confirm" : "question", status: .needs)
        }
        TaskBook.shared.ask(id, q)
        askTask = id
        let j = currentJunoIndex()
        turns[j].asked = AskedCard(question: q, taskID: id)
    }

    private func answerWork(_ answer: String, how: String, confirm: Bool) {
        guard let id = askTask else { return }
        let task = TaskBook.shared.tasks.first { $0.id == id }
        guard task?.question?.answer == nil else { return }
        // A question that was its own task closes with the answer; one on a bigger task lets the work carry on.
        let standalone = task?.kind == "question" || task?.kind == "confirm"
        TaskBook.shared.answer(id, answer, how: how, close: standalone || (confirm && answer == "No"))
        if let j = turns.lastIndex(where: { $0.asked?.taskID == id }) {
            turns[j].asked?.question.answer = answer; turns[j].asked?.question.how = how; turns[j].asked?.question.answeredAt = Date()
        }
        if !standalone { turnTask = id }
        askTask = nil
    }

    private func filedWork(_ items: [PlanItem]) {
        guard !items.isEmpty else { return }
        for it in items {
            let toReminders = it.destination.lowercased().contains("reminder")
            let id = TaskBook.shared.open(it.text, kind: toReminders ? "filed" : "note", status: toReminders ? .waiting : .closed,
                                          step: "Filed to \(it.destination.isEmpty ? "your notes" : it.destination)")
            if !toReminders { TaskBook.shared.update(id) { $0.result = "Filed to \(it.destination)" } }
            if let d = Self.parseDue(it.when) { TaskBook.shared.update(id) { $0.due = d } }
        }
        if let y = lastYou {
            let dest = items.first?.destination ?? "Reminders"
            var row = WorkRow(kind: .filed, title: items.count == 1 ? "Added to \(dest)" : "Filed \(items.count) items",
                              detail: items.count == 1 ? items[0].text : items.map(\.text).joined(separator: ", "))
            row.lines = items.map { "\($0.destination): \($0.text)" }
            turns[y].work.append(row)
        }
        Task { await AssistantStore.shared.reload() }
    }

    /// Back to listening: once it stays quiet for a moment, this turn's work is done.
    private func scheduleTurnEnd() {
        turnEndCheck?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.turnIsQuiet else { return }
            self.endTurnWork()
        }
        turnEndCheck = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: w)
    }

    private func endTurnWork() {
        if let id = turnTask {
            let reply = turns.last(where: { $0.speaker == .juno })?.text ?? ""
            TaskBook.shared.finish(id, result: reply.count > 280 ? String(reply.prefix(277)) + "…" : reply)
        }
        if let y = lastYou {
            for r in turns[y].work.indices where turns[y].work[r].end == nil { turns[y].work[r].end = Date() }
        }
    }

    // MARK: demo states for screenshots and UI review (-JunoDemo <state>)
    func loadDemo(_ name: String) {
        engineReady = true
        let you1 = Turn(speaker: .you, text: "Is the Great Wall of China visible from space?")
        var aria1 = Turn(speaker: .juno, text: "No. That's a common myth. From low Earth orbit the wall is far too narrow to make out with the naked eye; astronauts who looked for it, including China's Yang Liwei, said they couldn't see it. I'm certain on this one.")
        aria1.sources = [Source(title: "Wikipedia: Artificial structures visible from space", url: URL(string: "https://en.wikipedia.org/wiki/Artificial_structures_visible_from_space")!),
                         Source(title: "NASA: Great Wall", url: URL(string: "https://www.nasa.gov/image-article/great-wall/")!)]
        let you2 = Turn(speaker: .you, text: "Pull the table of the world's tallest buildings into Excel.")
        var aria2 = Turn(speaker: .juno, text: "Done. I saved the main table, 100 buildings with height, floors and city, as an Excel file.")
        aria2.files = [URL(fileURLWithPath: NSHomeDirectory() + "/Documents/Juno Exports/World's Tallest Buildings 2026-11-25.xlsx")]
        live = name != "idle" && name != "error" && name != "offline"
        bands = ["speaking", "listening", "hearing", "thinking-panel"].contains(name)
            ? [0.35, 0.7, 0.9, 0.55, 0.45, 0.3, 0.5, 0.2] : Array(repeating: 0, count: 8)
        if UserDefaults.standard.bool(forKey: "JunoDemoVoice"), ["speaking", "listening", "hearing"].contains(name) {
            // Recordings: a synthetic, speech-like signal (syllable bursts with a moving pitch).
            let start = Date()
            Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    let t = Date().timeIntervalSince(start)
                    let env = max(0, sin(t * 7.5)) * (0.6 + 0.4 * sin(t * 0.9))
                    let pitch = 2.5 + 2 * sin(t * 1.3)
                    if UserDefaults.standard.bool(forKey: "JunoDemoDry") { _ = env + pitch; return }
                    if UserDefaults.standard.bool(forKey: "JunoDemoLevelOnly") { self.outLevel = env * 0.15; return }
                    self.bands = (0..<8).map { i in max(0, env * exp(-pow(Double(i) - pitch, 2) / 3) * (0.8 + 0.2 * sin(t * 13 + Double(i)))) }
                    if name == "speaking" { self.outLevel = env * 0.15 } else { self.micLevel = env * 0.12 }
                }
            }
        }
        switch name {
        case "listening": state = .listening; turns = [you1, aria1]; micLevel = 0.05
        case "topics":
            // v0.12: a talk with its topic map (the map comes from -JunoDemoTopics, written by the engine's code).
            state = .listening
            turns = [Turn(speaker: .you, text: "Should I base myself in Tokyo or Kyoto?"),
                     Turn(speaker: .juno, text: "Tokyo is the big city with more hotels and nightlife; Kyoto is temples and a slower pace, and books up fast in April."),
                     Turn(speaker: .you, text: "Let's split it: week one Tokyo, week two Kyoto."),
                     Turn(speaker: .juno, text: "Good plan. Week one in Tokyo, then the train to Kyoto for week two. Nara is an easy day trip from Kyoto, and Hakone fits between them.")]
            // v0.13: the map file can carry the talk it came from ("turns": [[you, juno], ...]).
            if let pairs = TopicMapStore.shared.loadDemo() {
                turns = pairs.flatMap { [Turn(speaker: .you, text: $0.0), Turn(speaker: .juno, text: $0.1)] }
            }
            // v0.14: a few trace lines for the Thinking log in the bottom area.
            trace = [TraceItem(kind: "heard", text: turns.first?.text ?? ""),
                     TraceItem(kind: "memory", text: "Recalled: 2026-11-30: wants to see temples in spring"),
                     TraceItem(kind: "heard", text: turns.count > 2 ? turns[2].text : "")]
        case "hearing": state = .hearing; turns = [you1, aria1, Turn(speaker: .you, text: "Okay, and what about the pyramids")]; micLevel = 0.18
        case "thinking":
            state = .thinking; turns = [you1]
            heading = UserDefaults.standard.string(forKey: "JunoDemoHeading") ?? "Searching the web: Great Wall from orbit"
            trace = []
            // v0.17.1: events as the engine sends them, through the real handler (engine notes are dropped,
            // reasoning arrives cleaned, a tool step is one plain line). -JunoDemoEvents <file.json> replaces them.
            var evs: [[String: Any]] = [
                ["t": "trace", "kind": "heard", "text": you1.text],
                ["t": "trace", "kind": "route", "engine": true, "text": "Thinker: reasoning, the talker judged it needs reasoning (61 ms, by the talker)"],
                ["t": "thought", "replace": true, "id": 1, "text": "It's a popular claim that the wall can be seen from space. I think it's a myth, but I should check what astronauts actually reported rather than rely on memory."],
                ["t": "trace", "kind": "call", "tool": "web_search", "text": "Searching the web for Great Wall visible from orbit"]]
            if let p = UserDefaults.standard.string(forKey: "JunoDemoEvents"), let d = FileManager.default.contents(atPath: p),
               let a = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] { evs = a }
            evs.forEach(handleEvent)
        case "day":
            state = .listening
            habits = [HabitInfo(["id": "run", "name": "Run", "per_week": 3, "today": true, "streak": 2, "week": [true, false, true, false, false, false, false]]),
                      HabitInfo(["id": "read", "name": "Read 20 minutes", "per_week": 7, "today": false, "streak": 5, "week": [true, true, true, false, false, false, false]])]
            autoFiled = [PlanItem(["id": 1, "kind": "task", "text": "Call the dentist", "destination": "Reminders", "ok": true])]
            canUndo = true
            receipt = "Noted for your journal: tired but hopeful"
        case "research":
            state = .checking; activeTool = "research"
            turns = [Turn(speaker: .you, text: "Research whether the Great Wall is visible from space."),
                     Turn(speaker: .juno, text: "Let me research that. It takes about fifteen seconds.")]
            research = ResearchProgress(step: "read", text: "Reading 6 pages: britannica.com, nasa.gov, wikipedia.org, scientificamerican.com…")
            trace = [TraceItem(kind: "heard", text: "Research whether the Great Wall is visible from space."),
                     TraceItem(kind: "call", text: "Researching Is the Great Wall of China visible from space?", tool: "research"),
                     TraceItem(kind: "research", text: "Searching: Is the Great Wall of China visible from space; Great Wall visible from orbit astronaut; Great Wall space myth fact check"),
                     TraceItem(kind: "research", text: "Reading 6 pages: britannica.com, nasa.gov, wikipedia.org, scientificamerican.com, skyatnightmagazine.com, sciencefocus.com")]
        case "rich":
            state = .listening
            var a1 = Turn(speaker: .juno, text: "I've put a comparison table on screen: the iPhone wins on video, the Pixel on zoom and price.")
            a1.blocks = [DisplayBlock(kind: "table", body: "| Phone | Video | Zoom | Battery | Price |\n|---|---|---|---|---|\n| iPhone 17 Pro | **Best** | 8x | ~1 day | $1,099 |\n| Pixel 10 Pro | Good | **100x** | ~1 day | $999 |\n| Galaxy S26 | Good | 30x | **1.5 days** | $1,049 |")]
            var a2 = Turn(speaker: .juno, text: "Here are the steps as a flowchart on screen. The biggest wait is the appointment.")
            a2.blocks = [DisplayBlock(kind: "mermaid", body: "flowchart LR\n  A[Check visa type] --> B[Gather documents]\n  B --> C[Fill in the form]\n  C --> D[Pay the fee]\n  D --> E[Book appointment]\n  E --> F[Biometrics]\n  F --> G{Decision}\n  G -->|Approved| H[Travel]\n  G -->|Refused| I[Appeal or reapply]")]
            var a3 = Turn(speaker: .juno, text: "The sources are on screen as links.")
            a3.blocks = [DisplayBlock(kind: "links", body: "- [Apple: iPhone 17 Pro tech specs](https://www.apple.com/iphone/)\n- [MacRumors: iPhone 17 Pro vs Pixel 10 Pro](https://www.macrumors.com/)\n- [Tech Advisor camera test](https://www.techadvisor.com/)")]
            turns = [Turn(speaker: .you, text: "Compare these three phones in a table."), a1,
                     Turn(speaker: .you, text: "Draw the steps of applying for a visa as a flowchart."), a2,
                     Turn(speaker: .you, text: "Give me the sources as links."), a3]
        case "panel":
            state = .speaking; outLevel = 0.12
            var a1 = Turn(speaker: .juno, text: "The panel mostly agrees: keep your job for now and test the roastery on weekends. The founder would move faster than the others; the finance advisor wants six months of savings first. My take: run a two-month weekend pilot, then decide.")
            a1.lens = "🧑‍⚖️ Panel"
            turns = [Turn(speaker: .you, text: "Get a panel on this: should I quit my job to start a coffee roastery?"), a1]
            panel = [PanelTake(id: "founder", name: "Startup Advisor", emoji: "🚀", take: "Test demand with weekend markets first; quit once you have paying regulars."),
                     PanelTake(id: "pfadvisor", name: "Personal Finance Advisor", emoji: "💰", take: "Have six months of expenses saved before you give up a salary."),
                     PanelTake(id: "careercoach", name: "Career Coach", emoji: "🧭", take: "Negotiate a four-day week so you keep income while you build it.")]
        case "lens":
            state = .listening
            var a1 = Turn(speaker: .juno, text: "Pay the card first. At around 20% interest, clearing it is a guaranteed 20% return; investing rarely beats that. Then build a small emergency fund before you invest.")
            a1.lens = "💰 Personal Finance Advisor"
            turns = [Turn(speaker: .you, text: "Should I pay off my credit card or invest the $5,000?"), a1]
        case "paused":
            live = true; paused = true; state = .paused; turns = [you1, aria1]
        case "muted":
            state = .listening; turns = [you1, aria1]; micMuted = true
        case "voicemuted":
            state = .speaking; turns = [you1, aria1]; voiceMuted = true; outLevel = 0
        case "thinking-panel":
            state = .speaking; outLevel = 0.3
            turns = [you1, aria1]
            trace = [TraceItem(kind: "heard", text: "Is the Great Wall of China visible from space?"),
                     TraceItem(kind: "reasoning", text: "The user is asking about a well-known claim. I recall it's a myth, but I should check sources rather than rely on memory, and say how sure I am."),
                     TraceItem(kind: "call", text: "Searching the web for Great Wall of China visible from space", tool: "web_search"),
                     TraceItem(kind: "result", text: "6 sources in 820 ms"),
                     TraceItem(kind: "sources", text: "britannica.com, nasa.gov, en.wikipedia.org, scientificamerican.com"),
                     TraceItem(kind: "memory", text: "Recalled: 2026-11-20: talked about space photography and the ISS")]
        case "working":
            // The workspace mid-task: one finished turn on the Done tab, and the current one on the line.
            state = .working
            turns = [you1, aria1, Turn(speaker: .you, text: "Find Power BI analyst jobs in Sydney."),
                     Turn(speaker: .juno, text: "On it. I'll search the job sites and compare what fits you.")]
            trace = [TraceItem(kind: "heard", text: "Is the Great Wall of China visible from space?"),
                     TraceItem(kind: "call", text: "Searching the web for Great Wall of China visible from space", tool: "web_search"),
                     TraceItem(kind: "result", text: "6 sources in 820 ms"),
                     TraceItem(kind: "heard", text: "Find Power BI analyst jobs in Sydney"),
                     TraceItem(kind: "call", text: "Searching the web for Power BI analyst jobs Sydney", tool: "web_search"),
                     TraceItem(kind: "result", text: "12 results in 1.1 s"),
                     TraceItem(kind: "call", text: "Reading seek.com.au", tool: "read_page"),
                     TraceItem(kind: "call", text: "Saving the file", tool: "save_as")]
        case "tasks", "tasks-answered":
            // v0.11: the task list and the transcript rows (layout B), with an open question.
            state = .listening
            let now = Date()
            func ago(_ m: Double) -> Date { now.addingTimeInterval(-m * 60) }
            let q = JTQuestion(text: "Which fare should I watch for you?", options: ["Jetstar $89", "Virgin $129", "Both"], recommended: 0,
                               answer: name == "tasks-answered" ? "Jetstar $89" : nil, how: name == "tasks-answered" ? "by voice" : nil,
                               answeredAt: name == "tasks-answered" ? now : nil)
            var y1 = Turn(speaker: .you, text: "What's the cheapest flight to Sydney next Friday?")
            var worked = WorkRow(kind: .worked, title: "Worked"); worked.start = ago(0.3); worked.end = ago(0.3).addingTimeInterval(13)
            worked.lines = ["0.8s  Said: \"Checking the fares now.\"", "1.1s  Searched the web: flights Melbourne Sydney 18 December", "4.6s  Read 3 pages for prices", "13s  Answered"]
            var web1 = WorkRow(kind: .web, title: "Searched the web", detail: "flights Melbourne Sydney 18 December", tool: "web_search"); web1.end = now
            web1.lines = ["skyscanner.com.au: Cheap flights Melbourne to Sydney", "webjet.com.au: MEL to SYD fares", "virginaustralia.com: Book flights"]
            y1.work = [worked, web1]
            let j1 = Turn(speaker: .juno, text: "Jetstar has the cheapest at **$89**, leaving 6:05 am. Virgin is $129 at 7 am.")
            var y2 = Turn(speaker: .you, text: "Remind me to book it tonight")
            var rem = WorkRow(kind: .reminder, title: "Added to Reminders", detail: "Book Sydney flight · today 7 pm", tool: "add_reminder"); rem.end = now
            rem.lines = ["Task #14", "List: Personal"]
            y2.work = [rem]
            var j2 = Turn(speaker: .juno, text: "Done, it's in Reminders for 7 tonight. Which fare should I watch for you: Jetstar at 89 dollars, Virgin at 129, or both?")
            j2.asked = AskedCard(question: q, taskID: 15)
            pastTalks = [PastTalk(ended: ago(40), turns: [Turn(speaker: .you, text: "Move the dentist to Thursday at 3"),
                                                           Turn(speaker: .juno, text: "Moved: the dentist is now Thursday at 3 pm.")])]
            turns = [y1, j1, y2, j2]
            choice = name == "tasks-answered" ? nil : ChoicePrompt(question: q.text, options: q.options, quiz: false, allowOther: false)
            func t(_ id: Int, _ title: String, _ kind: String, _ st: JTStatus, _ created: Date, steps: [String] = [], due: Date? = nil, result: String? = nil) -> JTask {
                var x = JTask(id: id, title: title, kind: kind, status: st, created: created, updated: created)
                x.steps = steps.map { JTStep(at: created, text: $0) }; x.due = due; x.result = result
                if st == .closed { x.seconds = 13 }
                return x
            }
            let cal = Calendar.current
            let seven = cal.date(bySettingHour: 19, minute: 0, second: 0, of: now)!
            var needs = t(15, "Which fare to watch", "question", name == "tasks-answered" ? .closed : .needs, ago(0.2), steps: ["Asked: Which fare should I watch for you?"])
            needs.question = q
            TaskBook.shared.demo([
                needs,
                t(13, "Compare Sydney hotels near Circular Quay", "thinker", .progress, ago(2), steps: ["Searched the web: hotels Circular Quay", "The thinker took this", "Reading 4 pages"]),
                t(14, "Book Sydney flight", "reminder", .waiting, ago(0.5), steps: ["Added to Reminders, due today 7 pm"], due: seven),
                t(9, "Email Priya about the brief", "filed", .waiting, ago(1500), steps: ["Filed to Reminders"]),
                t(8, "Renew passport", "reminder", .planned, ago(3000), steps: ["Added to Reminders"], due: cal.date(byAdding: .day, value: 9, to: now)),
                t(7, "Pay the electricity bill", "reminder", .planned, ago(3100), steps: ["Added to Reminders"], due: cal.date(byAdding: .day, value: 3, to: now)),
                t(12, "Cheapest flight to Sydney next Friday", "web", .closed, ago(3), steps: ["Searched the web: flights Melbourne Sydney 18 December", "Read 3 pages for prices"], result: "Jetstar has the cheapest at $89, leaving 6:05 am."),
                t(11, "Morning check-in", "checkin", .closed, ago(250), steps: ["Read today's reminders and calendar"], result: "Morning brief shown"),
                t(10, "Move the dentist to Thursday at 3", "talk", .closed, ago(300), steps: ["Updated calendar: Dentist"], result: "Moved: the dentist is now Thursday at 3 pm."),
                t(6, "Weather in Melbourne this weekend", "web", .closed, ago(1440), steps: ["Searched the web: Melbourne weekend weather"]),
                t(5, "Evening wrap-up", "checkin", .closed, ago(1000), result: "Wrap-up shown"),
                t(4, "Find Power BI analyst jobs in Sydney", "web", .closed, ago(2900), steps: ["Searched the web: Power BI analyst jobs Sydney"]),
            ])
        case "replay":
            // v0.14.1: a turn the engine really produced (-JunoDemoReplay <file.json>: prompt, said, events), played
            // through the live event handler, so the question card shows exactly as a model-made one does.
            state = .listening
            TaskBook.shared.demo([])
            guard let p = UserDefaults.standard.string(forKey: "JunoDemoReplay"),
                  let d = try? Data(contentsOf: URL(fileURLWithPath: p)),
                  let r = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { break }
            let heard = r["prompt"] as? String ?? ""
            turns = [Turn(speaker: .you, text: heard), Turn(speaker: .juno, text: r["said"] as? String ?? "")]
            beginTurnWork(heard, continuing: false)
            for e in (r["events"] as? [[String: Any]]) ?? [] { handleEvent(e) }
        case "speaking": state = .speaking; turns = [you1, aria1, you2, aria2]; outLevel = 0.16
        case "cycle":
            // v0.16 presence checks: loop rest, listening, thinking, speaking (10 s) with a speech-like level at 16 Hz.
            turns = [you1, aria1]; state = .idle
            let start = Date()
            Timer.scheduledTimer(withTimeInterval: 1.0 / 16, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    let t = Date().timeIntervalSince(start), c = t.truncatingRemainder(dividingBy: 10)
                    let s: TalkState = c < 1.5 ? .idle : c < 4 ? .listening : c < 6 ? .thinking : c < 9 ? .speaking : .idle
                    if self.state != s { self.state = s }
                    let env = max(0, sin(t * 7.5)) * (0.6 + 0.4 * sin(t * 0.9)), pitch = 2.5 + 2 * sin(t * 1.3)
                    let voiced = s == .listening || s == .speaking
                    self.bands = (0..<8).map { i in voiced ? max(0, env * exp(-pow(Double(i) - pitch, 2) / 3)) : 0 }
                    self.micLevel = s == .listening ? env * 0.12 : 0
                    self.outLevel = s == .speaking ? env * 0.15 : 0
                }
            }
        case "confirm":
            state = .listening
            turns = [Turn(speaker: .you, text: "Remind me to call Mum at six tonight."),
                     Turn(speaker: .juno, text: "I'm about to add a reminder: Call Mum, due Wednesday 25 November at 6 PM.")]
            confirm = ConfirmCard(tool: "add_reminder", text: "Add a reminder: Call Mum, due today at 6 PM")
        case "error": state = .idle; error = "Microphone unavailable: permission was denied. Allow Juno in System Settings › Privacy & Security › Microphone."
        case "offline": state = .idle; online = false; turns = [you1, Turn(speaker: .juno, text: "No, it isn't visible to the naked eye from orbit. I'm offline, so I couldn't verify this online; this is from what I already know.")]
        default: state = .idle
        }
    }
}

/// Breaks the retain cycle between WKUserContentController and its handler.
final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ t: WKScriptMessageHandler) { target = t }
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(ucc, didReceive: message)
    }
}

/// The engine's web view, kept tiny and invisible but in the window so audio keeps running.
struct EngineHost: NSViewRepresentable {
    let controller: WebController
    func makeNSView(context: Context) -> WKWebView { controller.webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}


extension Notification.Name {
    static let junoFiled = Notification.Name("junoFiled")
}

/// One item of a filing plan: a task, event, idea, note or person, with where it goes.
struct HabitInfo: Identifiable, Equatable {
    let id: String
    let name: String
    let perWeek: Int
    let today: Bool
    let streak: Int
    /// Monday to Sunday of this week: done or not.
    let week: [Bool]
    init(_ d: [String: Any]) {
        id = (d["id"] as? String) ?? ((d["name"] as? String) ?? UUID().uuidString)
        name = (d["name"] as? String) ?? ""
        perWeek = (d["per_week"] as? Int) ?? 7
        today = (d["today"] as? Bool) ?? false
        streak = (d["streak"] as? Int) ?? 0
        week = ((d["week"] as? [Any]) ?? []).map { v in if let b = v as? Bool { return b }; return ((v as? Int) ?? 0) > 0 }
    }
}

struct PlanItem: Identifiable, Equatable {
    var id: Int
    var kind: String
    var text: String
    var destination: String
    var area: String
    var when: String
    var priority: String
    var detail: String
    var ok: Bool?
    var error: String?

    init(_ d: [String: Any]) {
        id = (d["id"] as? Int) ?? Int((d["id"] as? NSNumber)?.intValue ?? 0)
        kind = (d["kind"] as? String) ?? "task"
        text = (d["text"] as? String) ?? ""
        destination = (d["destination"] as? String) ?? ""
        area = (d["area"] as? String) ?? "Personal"
        when = (d["when"] as? String) ?? ""
        priority = (d["priority"] as? String) ?? ""
        detail = (d["detail"] as? String) ?? ""
        ok = d["ok"] as? Bool
        error = d["error"] as? String
    }

    var dict: [String: Any] {
        ["id": id, "kind": kind, "text": text, "destination": destination, "area": area, "when": when,
         "priority": priority, "detail": detail]
    }

    var symbol: String {
        switch kind {
        case "event": return "calendar"
        case "idea": return "lightbulb"
        case "note": return "doc.text"
        case "person": return "person.crop.circle"
        default: return "checklist"
        }
    }
}
