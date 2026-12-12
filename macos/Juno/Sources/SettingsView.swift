import AVFoundation
import AppKit
import EventKit
import SwiftUI
import ServiceManagement

enum SettingsTab: String, CaseIterable, Identifiable {
    case general, appearance, voice, brain, assistant, online, privacy, memory
    var id: String { rawValue }
    var title: String {
        switch self {
        case .general: return "General"
        case .appearance: return "Appearance"
        case .voice: return "Voice"
        case .brain: return "Brain map"
        case .assistant: return "Assistant"
        case .online: return "Online"
        case .privacy: return "Privacy"
        case .memory: return "Memory"
        }
    }
    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .appearance: return "paintpalette"
        case .voice: return "waveform"
        case .brain: return "point.3.connected.trianglepath.dotted"
        case .assistant: return "checklist"
        case .online: return "globe"
        case .privacy: return "hand.raised"
        case .memory: return "brain.head.profile"
        }
    }
}

@MainActor
final class SettingsNav: ObservableObject {
    @Published var tab: SettingsTab = .general
}

/// The Settings window (⌘,): a sidebar of grouped native sections.
struct SettingsView: View {
    @EnvironmentObject var nav: SettingsNav
    var body: some View {
        NavigationSplitView {
            List(SettingsTab.allCases, selection: Binding(get: { nav.tab }, set: { if let t = $0 { nav.tab = t } })) { t in
                Label(t.title, systemImage: t.symbol).tag(t)
            }
            .amoledList()
            .navigationSplitViewColumnWidth(170)
        } detail: {
            Group {
                switch nav.tab {
                case .general: GeneralSettings()
                case .appearance: AppearanceSettings()
                case .voice: VoiceSettings()
                case .brain: BrainMapSettings()
                case .assistant: AssistantSettings()
                case .online: OnlineSettings()
                case .privacy: PrivacySettings()
                case .memory: MemorySettings()
                }
            }
            .formStyle(.grouped)
            .amoledList()
            .navigationTitle(nav.tab.title)
        }
        .frame(minWidth: 680, minHeight: 500)
    }
}

struct AppearanceSettings: View {
    var body: some View { AppearancePresenceSettings() }
}

struct ThemeCard: View {
    let theme: JunoTheme
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                JunoLogo(size: 84).environment(\.junoTheme, theme)
                Text(theme.name).font(.headline)
                Text(theme.blurb).font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 4) {
                    ForEach(Array(theme.colors.enumerated()), id: \.offset) { _, c in
                        Circle().fill(c).frame(width: 12, height: 12)
                    }
                }
            }
            .padding(12)
            .frame(width: 150)
            .background(selected ? theme.accent.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(selected ? theme.accent : Color.secondary.opacity(0.25), lineWidth: selected ? 2 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(theme.name) theme")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct GeneralSettings: View {
    @EnvironmentObject var prefs: Prefs
    @State private var loginTick = false
    @AppStorage("junoNewConversationMinutes") private var newConvMinutes: Double = 30
    @AppStorage(NoticeStore.hideSeriousKey) private var hideSeriousInTalk = false   // v0.18
    @EnvironmentObject var model: ModelProcess
    var body: some View {
        Form {
            Section("Quick access") {
                Toggle("Global shortcut ⌃⌥Space to talk to \(AssistantName.current)", isOn: $prefs.globalHotkey)
                Toggle("Show Juno in the menu bar", isOn: $prefs.menuBarIcon)
            }
            Section {
                Toggle("Show serious problems while talking", isOn: Binding(get: { !hideSeriousInTalk }, set: { hideSeriousInTalk = !$0 }))
                Text("A model failing, memory running out or a voice falling back shows as a small card in Talk, even mid-conversation. Everything else waits until the turn ends. Either way it goes to the Notifications panel, which keeps 7 days.")
                    .font(.callout).foregroundStyle(.secondary)
            } header: { Text("Notifications") }
            Section {
                Picker("Orchestrator", selection: $prefs.orchestrator) {
                    Text("Auto").tag("auto"); Text("Ask first").tag("ask"); Text("Off").tag("off")
                }
                .pickerStyle(.segmented)
                Text("\(AssistantName.current) answers through the installed specialist that fits each question (a small \"lens\" chip shows which). Ask first: she offers to bring them in. Off: \(AssistantName.current) answers alone. Routing runs on this Mac.")
                    .font(.callout).foregroundStyle(.secondary)
            } header: { Text("Orchestrator") }
            Section {
                Stepper("Start a new conversation after \(Int(newConvMinutes)) min idle", value: $newConvMinutes, in: 5...240, step: 5)
                Toggle("Keep Juno ready in the background", isOn: $prefs.keepReady)
                    .disabled(!prefs.menuBarIcon)
                if prefs.keepReady {
                    Stepper("Unload after \(Int(prefs.idleUnloadHours)) h idle", value: $prefs.idleUnloadHours, in: 1...24, step: 1)
                }
                Toggle("Open Juno at login", isOn: Binding(
                    get: { SMAppService.mainApp.status == .enabled },
                    set: { on in
                        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
                        catch { NSLog("Juno: login item: \(error.localizedDescription)") }
                        loginTick.toggle()
                    }))
                    .id(loginTick)
            } header: {
                Text("Start-up")
            } footer: {
                Text("With the window closed, \(AssistantName.current) stays loaded in the menu bar and answers at once (about 9 GB with the Best brains). She unloads after the idle time and loads again when you open her or press ⌃⌥Space.")
            }
            Section {
                HStack(spacing: 14) {
                    JunoLogo(size: 64)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Juno").font(.title2.weight(.semibold))
                        Text("\(AssistantName.current), a private voice assistant that runs on this Mac.").foregroundStyle(.secondary)
                    }
                }
            }
            Section("Keyboard") {
                ShortcutRow(keys: "Space", action: "Start talking · end your turn · interrupt \(AssistantName.current)")
                ShortcutRow(keys: "Esc", action: "Cancel a pending action, or end the conversation")
                ShortcutRow(keys: "Return", action: "Confirm a pending action")
                ShortcutRow(keys: "⌘1  ⌘2", action: "Talk · History")
                ShortcutRow(keys: "⌘,", action: "Settings")
            }
            Section {
                Button("Show Welcome Again") { AppActions.showOnboarding() }
            }
            Section("Advanced") {
                LabeledContent("Python", value: model.pythonPath).textSelection(.enabled)
                HStack {
                    Button("Restart \(AssistantName.current)") { model.restart(voice: prefs.voice, persona: prefs.persona, brain: prefs.brain) }
                    Button("Show Log") { NSWorkspace.shared.open(ModelProcess.logURL) }
                }
            }
        }
    }
}

struct ShortcutRow: View {
    let keys: String
    let action: String
    var body: some View {
        LabeledContent {
            Text(action).foregroundStyle(.secondary)
        } label: {
            Text(keys).font(.system(.body, design: .rounded).weight(.medium))
        }
    }
}

struct VoiceSettings: View {
    @EnvironmentObject var prefs: Prefs
    @EnvironmentObject var web: WebController
    /// v0.10.1: a change applies within a few seconds, mid-conversation too; say what the engine is using.
    private var voiceStatus: String {
        guard web.live else { return "Applies at once: the next thing \(AssistantName.current) says uses the new voice." }
        guard let v = web.engineVoice else { return "Applies from the next sentence." }
        return v == prefs.voice ? "Speaking now as \(Voices.name(v))." : "Switching to \(Voices.name(prefs.voice)) from the next sentence…"
    }
    private var noiseNote: String {
        switch prefs.noiseMode {
        case "standard": return "Any sound loud enough counts as you talking. Fine in a quiet room."
        case "headphones": return "Nothing plays into the mic, so \(AssistantName.current) reacts quickest. Use with headphones."
        default: return "Music or a TV in the room won't stop \(AssistantName.current). Speak clearly near the Mac to interrupt."
        }
    }
    var body: some View {
        Form {
            Section {
                TextField("Name", text: $prefs.assistantName).textFieldStyle(.roundedBorder).frame(maxWidth: 220)
            } header: { Text("Assistant") } footer: {
                Text("What you call your assistant. Used everywhere: in what it says, the captions and your vault. Applies from the next conversation.")
            }
            Section {
                ForEach(Voices.all, id: \.id) { v in
                    HStack {
                        ChoiceRow(title: v.name, subtitle: v.note, selected: prefs.voice == v.id) { prefs.voice = v.id }
                        PreviewButton(voice: v.id)
                    }
                }
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(voiceStatus)
                    Text("Breeze TTS 2: research and non-commercial weights, for your personal use only. Ming 3.0 TTS: MIT licence. If Breeze can't load or memory is tight, \(AssistantName.current) speaks with Ming Emma. You can also ask: “switch to Ming James”.")
                }
            }
            Section {
                Picker("Background noise handling", selection: $prefs.noiseMode) {
                    Text("Standard").tag("standard")
                    Text("Music-tolerant").tag("music")
                    Text("Headphones").tag("headphones")
                }
                .pickerStyle(.radioGroup)
                Text(noiseNote).foregroundStyle(.secondary).font(.callout)
                LabeledContent("Interrupt sensitivity") {
                    HStack {
                        Text("Rarely").font(.caption).foregroundStyle(.secondary)
                        Slider(value: $prefs.interruptSensitivity, in: 0...1)
                            .frame(maxWidth: 220)
                            .accessibilityValue("\(Int(prefs.interruptSensitivity * 100)) percent")
                        Text("Quickly").font(.caption).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Talking over \(AssistantName.current)")
            } footer: {
                Text("Applies right away, even mid-conversation. Music-tolerant mode uses a small on-device speech detector (Silero VAD); nothing leaves your Mac.")
            }
        }
    }
}

struct BrainSettings: View {
    @EnvironmentObject var prefs: Prefs
    @EnvironmentObject var web: WebController
    @AppStorage("junoCloudNotes") private var cloudNotes = true
    @AppStorage("junoCloudNotesProvider") private var notesProvider = "anthropic"
    var body: some View {
        Form {
            Section {
                Toggle("Conversation notes in the cloud", isOn: $cloudNotes)
                    .onChange(of: cloudNotes) { _, on in web.sendToEngine(["type": "analyst", "on": on]) }
                Picker("Notes written by", selection: $notesProvider) {
                    Text("Claude Haiku").tag("anthropic")
                    Text("Gemini").tag("google")
                }
                .disabled(!cloudNotes)
            } header: {
                Text("Conversation notes")
            } footer: {
                Text("\(AssistantName.current)'s quick voice answers every turn from short notes that a bigger model keeps behind it: the topic, what's still open and what to ask next. With this on, the conversation text goes to the model you pick (it uses your key from Cloud keys), and hard requests such as research or \"think it through\" are worked on there too, after one spoken line. Off, or offline, the notes are written here on your Mac. On/off applies from your next turn; a new provider from the next start.")
            }
            Section {
                Toggle("Show thinking", isOn: $prefs.showThinking)
            } footer: {
                Text("A Talk panel shows \(AssistantName.current)'s reasoning (never spoken) and what she did: tools, searches, pages, sources and memory. Also saved, collapsed, in the session note.")
            }
            Section {
                Toggle("Thinker reasons first", isOn: $prefs.thinkFirst)
            } footer: {
                Text("The thinker reasons silently before answering: about 10 to 15 s more on those turns. Chat and simple actions are not slowed.")
            }
        }
    }
}

struct OnlineSettings: View {
    @EnvironmentObject var prefs: Prefs
    @EnvironmentObject var web: WebController
    var body: some View {
        Form {
            Section {
                Picker("Fact-check", selection: $prefs.factCheckChoice) {
                    Text("Smart").tag("smart")
                    Text("Always").tag("always")
                    Text("Off").tag("off")
                }
                .pickerStyle(.segmented)
                Text(prefs.factCheckChoice == "smart"
                     ? "Checks online only when it matters: recent or time-sensitive questions, claims that look doubtful, specific numbers or quotes, health, legal and money specifics, or when you ask (\"are you sure?\"). Chat, opinions, advice and well-known facts are answered straight away."
                     : prefs.factCheckChoice == "always" ? "Checks online for every factual question. Slower: about 3 to 4 seconds more on those turns."
                     : "Never checks online unless you ask \(AssistantName.current) to look something up.")
                    .font(.callout).foregroundStyle(.secondary)
                LabeledContent("Status") {
                    Label(web.online ? "Online" : "Offline", systemImage: web.online ? "wifi" : "wifi.slash")
                        .foregroundStyle(web.online ? Color.secondary : Color.orange)
                }
            } footer: {
                Text("Online, \(AssistantName.current) checks facts on the web and shows her sources. Only the search words leave the Mac, never the conversation or your profile. Offline, she says she couldn't verify.")
            }
            Section("Tabs") {
                Stepper("Max tabs per request: \(prefs.maxTabs)", value: $prefs.maxTabs, in: 1...30)
                Stepper("Ask first above: \(prefs.confirmTabs) tabs", value: $prefs.confirmTabs, in: 1...30)
                Text("For research, \(AssistantName.current) can open several sites at once (\"open LinkedIn, Seek and Indeed\", \"open the top 5 results\", \"open the sources\"), each in a new tab, in order.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            SearchBackendSection()
            Section("Research") {
                Text("Ask \(AssistantName.current) to research something (\"research whether…\", \"compare…\") and she plans a few searches, reads 5 to 10 pages at once, and answers with the sites she used, noting where they disagree. It takes about 20 to 30 seconds; say anything to interrupt. Ask for deep research for a longer written brief you can save. The sources and quotes are kept in the session note.")
                    .foregroundStyle(.secondary)
            }
            Section("Browser and exports") {
                Text("\(AssistantName.current) can open links, read public pages, pull tables and video transcripts, and save them to Documents › Juno Exports. She can't log in, fill in forms, buy, post or download files.")
                    .foregroundStyle(.secondary)
                Button("Open Exports Folder") {
                    let u = JunoPaths.exports
                    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(u)
                }
            }
        }
    }
}

/// Where web searches go. Stored in ~/Library/Application Support/Juno/search.json (owner-only),
/// which the engine reads on every search, so changes apply at once.
struct SearchBackendSection: View {
    enum Backend: String, CaseIterable, Identifiable {
        case duckduckgo, searxng, brave
        var id: String { rawValue }
        var label: String {
            switch self {
            case .duckduckgo: return "DuckDuckGo (no key)"
            case .searxng: return "My SearXNG server"
            case .brave: return "Brave Search API"
            }
        }
    }
    static let url = JunoPaths.support("search.json")

    @State private var backend: Backend = .duckduckgo
    @State private var searxURL = ""
    @State private var braveKey = ""
    @State private var loaded = false

    var body: some View {
        Section {
            Picker("Search with", selection: $backend) {
                ForEach(Backend.allCases) { Text($0.label).tag($0) }
            }
            if backend == .searxng {
                TextField("SearXNG address", text: $searxURL, prompt: Text("http://localhost:8888"))
                    .textContentType(.URL)
            }
            if backend == .brave {
                SecureField("Brave API key", text: $braveKey)
            }
        } header: {
            Text("Search engine")
        } footer: {
            Text(backend == .duckduckgo
                 ? "The default. Wikipedia is used as one source among many. Reputable sites are preferred and every source shows its site."
                 : "If this backend fails, \(AssistantName.current) falls back to DuckDuckGo. The key is stored only on this Mac, readable only by you.")
        }
        .onAppear(perform: load)
        .onChange(of: backend) { _, _ in save() }
        .onChange(of: searxURL) { _, _ in save() }
        .onChange(of: braveKey) { _, _ in save() }
    }

    private func load() {
        if let d = try? Data(contentsOf: Self.url), let o = try? JSONSerialization.jsonObject(with: d) as? [String: String] {
            backend = Backend(rawValue: o["backend"] ?? "") ?? .duckduckgo
            searxURL = o["searxng_url"] ?? ""
            braveKey = o["brave_key"] ?? ""
        }
        DispatchQueue.main.async { loaded = true }
    }

    private func save() {
        guard loaded else { return }
        let o = ["backend": backend.rawValue, "searxng_url": searxURL.trimmingCharacters(in: .whitespaces),
                 "brave_key": braveKey.trimmingCharacters(in: .whitespaces)]
        guard let d = try? JSONSerialization.data(withJSONObject: o) else { return }
        try? FileManager.default.createDirectory(at: Self.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: Self.url.path, contents: d, attributes: [.posixPermissions: 0o600])
    }
}

struct PrivacySettings: View {
    @State private var tick = 0
    var body: some View {
        Form {
            Section("What stays on this Mac") {
                Label("Speech recognition, the language model and the voice all run locally.", systemImage: "lock.shield")
                Label("Conversations are saved only to your Obsidian vault.", systemImage: "doc.text")
                Label("Online fact-check sends only search words or a link.", systemImage: "globe")
            }
            VisionPrivacySection()
            ScreenAwarenessSection()
            Section("Permissions") {
                PermissionRow(title: "Microphone", status: Self.av(AVCaptureDevice.authorizationStatus(for: .audio)),
                              pane: "Privacy_Microphone") {
                    AVCaptureDevice.requestAccess(for: .audio) { _ in Task { @MainActor in tick += 1 } }
                }
                PermissionRow(title: "Calendar", status: Self.ek(EKEventStore.authorizationStatus(for: .event)),
                              pane: "Privacy_Calendars") {
                    Task { _ = try? await EKEventStore().requestFullAccessToEvents(); tick += 1 }
                }
                PermissionRow(title: "Reminders", status: Self.ek(EKEventStore.authorizationStatus(for: .reminder)),
                              pane: "Privacy_Reminders") {
                    Task { _ = try? await EKEventStore().requestFullAccessToReminders(); tick += 1 }
                }
                PermissionRow(title: "Screen Recording", status: CGPreflightScreenCaptureAccess() ? .allowed : .onFirstUse,
                              pane: "Privacy_ScreenCapture", request: nil)
                PermissionRow(title: "Automation (Music, Mail, Messages)", status: .onFirstUse, pane: "Privacy_Automation", request: nil)
            }
            .id(tick)
        }
    }
}

enum PermissionStatus { case allowed, notYet, denied, onFirstUse }

extension PrivacySettings {
    static func av(_ s: AVAuthorizationStatus) -> PermissionStatus {
        s == .authorized ? .allowed : (s == .notDetermined ? .notYet : .denied)
    }
    static func ek(_ s: EKAuthorizationStatus) -> PermissionStatus {
        s == .fullAccess ? .allowed : (s == .notDetermined ? .notYet : .denied)
    }
}

struct VisionPrivacySection: View {
    @AppStorage("junoVisionEnabled") private var enabled = true
    @AppStorage("junoVisionExcludeMessages") private var excludeMessages = true
    @AppStorage("junoVisionExcluded") private var excluded = ScreenLook.defaultExcluded.joined(separator: ", ")
    var body: some View {
        Section {
            Toggle("Let \(AssistantName.current) look at the screen or an image when I ask", isOn: $enabled)
            Toggle("Never look at Messages", isOn: $excludeMessages).disabled(!enabled)
            VStack(alignment: .leading, spacing: 4) {
                Text("Never look at these apps")
                TextField("App names, separated by commas", text: $excluded, axis: .vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(2...4)
            }
            .disabled(!enabled)
        } header: {
            Text("Screen and images")
        } footer: {
            Text("Only on request, never in the background. A red \"Looking at your screen\" badge shows while \(AssistantName.current) captures. Excluded apps are refused, or hidden from full-screen captures. Images are read by the local Qwen3.5 9B model (loaded only for these questions), never sent online, and deleted right after unless you say \"save this screenshot\". The note records only which app and window were looked at. Password fields show as dots on screen, so their contents are never captured.")
        }
    }
}

struct PermissionRow: View {
    let title: String
    let status: PermissionStatus
    let pane: String
    let request: (() -> Void)?
    var body: some View {
        LabeledContent(title) {
            HStack {
                switch status {
                case .allowed: Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                case .denied: Label("Denied", systemImage: "xmark.circle").foregroundStyle(.orange)
                case .notYet: Text("Not yet").foregroundStyle(.secondary)
                case .onFirstUse: Text("Asked on first use").foregroundStyle(.secondary)
                }
                if status == .notYet, let request { Button("Allow…", action: request) }
                else if status != .allowed { Button("Open Settings") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
                } }
            }
            .fixedSize()
        }
    }
}

struct MemorySettings: View {
    var body: some View {
        Form {
            Section {
                LabeledContent("Vault") { Text(Vault.url.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                VaultLocationRow()
                HStack {
                    Button("Open Profile.md") { Vault.open(Vault.url.appendingPathComponent("Profile.md")) }
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([Vault.url.appendingPathComponent("Profile.md")])
                    }
                    Button("Open the Vault Index") { Vault.open(Vault.indexURL) }
                }
            } header: {
                Text("What \(AssistantName.current) remembers")
            } footer: {
                Text("After each conversation \(AssistantName.current) adds a summary to the note and new facts to Profile.md. She never deletes lines there, so your edits win. Each conversation starts with the profile and the three latest summaries.")
            }
        }
    }
}

/// Settings › Appearance › Orb: the particle orb.
struct OrbSettingsSection: View {
    @AppStorage("junoOrbSensitivity") private var sensitivity = 1.0
    @AppStorage("junoOrbDensity") private var density = "medium"
    @AppStorage("junoOrbGlow") private var glow = 0.6
    @AppStorage("junoOrbPalette") private var palette = "nebula"
    @AppStorage("junoOrbShadow") private var shadow = true
    @AppStorage("junoOrbShadowIntensity") private var shadowIntensity = 0.6
    var body: some View {
        Section {
            LabeledContent("Sensitivity") {
                Slider(value: $sensitivity, in: 0.3...3.0) { Text("Sensitivity") } minimumValueLabel: {
                    Image(systemName: "speaker.wave.1")
                } maximumValueLabel: {
                    Image(systemName: "speaker.wave.3")
                }
            }
            Picker("Particle density", selection: $density) {
                Text("Low").tag("low"); Text("Medium").tag("medium"); Text("High").tag("high")
            }
            .pickerStyle(.segmented)
            LabeledContent("Glow") { Slider(value: $glow, in: 0...1) }
            Toggle("Orb backdrop glow", isOn: $shadow)
            LabeledContent("Glow intensity") { Slider(value: $shadowIntensity, in: 0...1) }
                .disabled(!shadow)
            Picker("Colours", selection: $palette) {
                Text("Nebula").tag("nebula")
                Text("Follow theme").tag("theme")
            }
            .pickerStyle(.segmented)
        } header: {
            Text("Orb")
        } footer: {
            Text("A sphere of glowing particles that moves with the voice being heard or spoken: different pitches move different parts of it, and loudness brightens it. Low density uses the least power. It holds still with Reduce Motion.")
        }
    }
}

/// Settings › Privacy › Screen awareness.
struct ScreenAwarenessSection: View {
    @AppStorage("junoScreenAwareness") private var mode = "request"
    var body: some View {
        Section {
            Picker("Screen awareness", selection: $mode) {
                Text("Off").tag("off")
                Text("On request").tag("request")
                Text("Always aware").tag("always")
            }
            .pickerStyle(.radioGroup)
        } header: {
            Text("Live screen")
        } footer: {
            Text("On request: say “watch my screen” (or use the menu bar) and \(AssistantName.current) keeps a light, text-only sense of the front window until you say “stop watching”. Always aware: this runs whenever a conversation is live, so “what's this?” just works; it pauses when the conversation ends or after 10 minutes without changes. Either way: excluded apps are never captured, only the window's text is read on this Mac, nothing goes online, frames are kept in memory only, and the session note records just “watched: app, window”.")
        }
    }
}


/// Settings > Assistant: check-in times (also changeable by voice), where things are filed, learned rules.
struct AssistantSettings: View {
    @ObservedObject var store = AssistantStore.shared
    @State private var rules: [String] = []
    private static let rulesURL = JunoPaths.support("assistant.json")

    var body: some View {
        Form {
            Section {
                Toggle("Daily check-ins", isOn: $store.checkinsOn)
                timeRow("Morning brief", $store.briefTime)
                timeRow("Wrap-up", $store.wrapupTime)
            } header: { Text("Check-ins") } footer: {
                Text("The Assistant window opens with today's events, what's due and what's overdue. You can also say \"move my morning brief to 8\". A check-in more than two hours late is skipped.")
            }
            Section {
                CalendarSettings()
            } header: { Text("Calendar") } footer: {
                Text("What the Calendar area shows. The same settings are behind its gear button.")
            }
            Section {
                LabeledContent("Tasks", value: "Reminders: Freelance, Job Search, Personal, Subscriptions, Shopping")
                LabeledContent("Events", value: "Calendar")
                LabeledContent("Ideas", value: "Apple Notes, folder Ideas (tagged)")
                LabeledContent("Notes", value: "A folder in your Obsidian vault")
                LabeledContent("People", value: "The People note in your vault")
                LabeledContent("History", value: "Vault folder Assistant, and Assistant log.md")
            } header: { Text("Where things go") } footer: {
                Text("\(AssistantName.current) shows one card with everything she's about to file; nothing is filed until you say OK. Ideas need permission for Juno to use Notes the first time.")
            }
            Section {
                if rules.isEmpty {
                    Text("None yet. When you correct where something goes, \(AssistantName.current) remembers it here.").foregroundStyle(.secondary)
                }
                ForEach(rules, id: \.self) { r in
                    HStack {
                        Text(r).font(.callout)
                        Spacer()
                        Button { remove(r) } label: { Image(systemName: "trash") }.buttonStyle(.plain).help("Forget this rule")
                    }
                }
            } header: { Text("Rules learned from your corrections") }
        }
        .onAppear(perform: load)
    }

    private func timeRow(_ title: String, _ value: Binding<String>) -> some View {
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        return DatePicker(title, selection: Binding(
            get: { f.date(from: value.wrappedValue) ?? Date() },
            set: { value.wrappedValue = f.string(from: $0) }), displayedComponents: .hourAndMinute)
            .disabled(!store.checkinsOn)
    }

    private func load() {
        guard let d = try? Data(contentsOf: Self.rulesURL),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { rules = []; return }
        rules = (o["rules"] as? [String]) ?? []
    }

    private func remove(_ r: String) {
        guard let d = try? Data(contentsOf: Self.rulesURL),
              var o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        o["rules"] = ((o["rules"] as? [String]) ?? []).filter { $0 != r }
        if let out = try? JSONSerialization.data(withJSONObject: o, options: .prettyPrinted) { try? out.write(to: Self.rulesURL) }
        load()
    }
}

/// Settings > Memory: where the Obsidian vault is. Nothing is moved; Juno just reads and writes there after a restart.
struct VaultLocationRow: View {
    @AppStorage("junoVaultPath") private var path = ""
    var body: some View {
        HStack {
            Button("Choose Vault Folder…") {
                let p = NSOpenPanel()
                p.canChooseDirectories = true
                p.canChooseFiles = false
                p.directoryURL = Vault.url
                p.prompt = "Use This Vault"
                if p.runModal() == .OK, let u = p.url { path = u.path }
            }
            if !path.isEmpty {
                Button("Use the Default") { path = "" }
            }
            Spacer()
            if (path.isEmpty ? Vault.defaultURL.path : path) != Vault.url.path {
                Text("Takes effect when Juno restarts.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
