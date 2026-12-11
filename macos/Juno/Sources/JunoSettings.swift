import Foundation
import SwiftUI

/// Juno's language model. Fast is the default and the fallback.
enum Brain: String, CaseIterable, Identifiable {
    case fast = "mlx-community/Qwen3-4B-Instruct-2507-4bit"
    case deeper = "mlx-community/Qwen3-8B-4bit"
    var id: String { rawValue }
    var label: String { self == .fast ? "Fast · Qwen3 4B" : "Deeper · Qwen3 8B" }
    var footer: String {
        self == .fast ? "About 1-2 s to the first word, about 30 tokens/s on this Mac."
                      : "About 2-3.5 s to the first word, about 15 tokens/s."
    }
    /// Hybrid models that can reason before answering ("Think first").
    var canThink: Bool { self != .fast }
}

/// Juno's voices (owner's choice, 8 Dec 2026): Breeze TTS 2 (default) and Ming 3.0. Kokoro, Qwen3-TTS, the Mac
/// voices and the older packs are no longer offered.
enum Voices {
    static let builtIn: [(id: String, name: String, note: String)] = [
        ("breeze:female", "Breeze (woman)", "warm and clear; the default"),
        ("breeze:male", "Breeze (man)", "warm and clear"),
        ("ming:US_Emma", "Ming Emma", "American woman"),
        ("ming:US_James", "Ming James", "American man"),
    ]
    static var all: [(id: String, name: String, note: String)] { builtIn }
    static let defaultVoice = "breeze:female"
    /// Display name for a voice id, including voices from older sessions.
    static func name(_ id: String) -> String {
        if let v = all.first(where: { $0.id == id }) { return v.name }
        if id.isEmpty { return "Voice" }
        let parts = id.split(separator: "_")
        return parts.count == 2 ? parts[1].capitalized : id
    }
    static func valid(_ v: String?) -> String { all.contains { $0.id == v } ? v! : defaultVoice }
}

/// Personalities: layered specs (identity, ranked values, epistemic and anti-sycophancy rules,
/// spoken style, memory and tool rules, examples) shipped in Resources/personas.json. The owner
/// can edit each one in Settings; edits are stored per personality. "Custom" is free text.
struct Personality: Identifiable, Decodable {
    let id: String
    let name: String
    let summary: String
    let text: String
}

enum Personas {
    /// Juno's own personalities (Analyst, Sparring Partner, Mentor, Free Spirit, French Tutor, Jyotish
    /// Astrologer), each its own compact character spec (Resources/professionals.json).
    static let presets: [Personality] = ProSpecs.builtIns.map {
        Personality(id: $0.id, name: $0.name, summary: $0.role.prefix(1).uppercased() + $0.role.dropFirst(), text: $0.text ?? $0.compiled())
    }
    static let defaultID = "analyst"
    static let customID = "custom"
    static let customStarter = "IDENTITY\nYou are Juno. Describe who Juno should be here.\n\nVALUES, IN ORDER\n1. Truth. 2. Usefulness. 3. Comfort.\n\nRULES\n- Correct me plainly when I'm wrong. Never flatter me."
    static func preset(_ id: String) -> Personality? { presets.first { $0.id == id } }
    static func name(_ id: String) -> String {
        if id == customID { return "Custom" }
        if let p = preset(id) { return p.name }
        return MainActor.assumeIsolated { Marketplace.shared.item(id)?.name } ?? id
    }
    /// Which personality a saved persona text came from (older notes store only the text).
    static func nameForText(_ text: String) -> String {
        if let p = presets.first(where: { $0.text == text }) { return p.name }
        if text.hasPrefix("IDENTITY") {
            for p in presets where text.contains(p.text.split(separator: "\n").dropFirst().first.map(String.init) ?? "\u{0}") {
                return p.name
            }
        }
        // Presets from earlier versions of Juno
        if text.contains("warm, kind and encouraging") || text.contains("warm and curious companion") { return "Warm companion" }
        if text.contains("wise and friendly teacher") { return "Thoughtful teacher" }
        if text.contains("life coach") { return "Coach" }
        return text.isEmpty ? "" : "Custom"
    }
}

/// The assistant's name, readable anywhere (labels, captions). Set from Prefs.assistantName.
enum AssistantName {
    nonisolated(unsafe) static var current: String = UserDefaults.standard.string(forKey: "junoAssistantName") ?? "Juno"
}

/// User settings, stored in UserDefaults.
@MainActor
final class Prefs: ObservableObject {
    private let d = UserDefaults.standard

    @Published var voice: String { didSet { d.set(voice, forKey: "junoVoice") } }
    @Published var brain: Brain { didSet { d.set(brain.rawValue, forKey: "junoBrain") } }
    /// One assistant, no personalities: kept only so older code paths and saved notes still read.
    @Published var personality: String = "assistant"
    /// The assistant's name: one setting used in the prompt, captions, labels and the vault.
    @Published var assistantName: String = UserDefaults.standard.string(forKey: "junoAssistantName") ?? "Juno" {
        didSet {
            let n = assistantName.trimmingCharacters(in: .whitespacesAndNewlines)
            if n.isEmpty { assistantName = "Juno"; return }
            UserDefaults.standard.set(n, forKey: "junoAssistantName")
            AssistantName.current = n
        }
    }
    /// Reason before answering (hidden from speech). Only for brains that can think.
    @Published var thinkFirst: Bool { didSet { d.set(thinkFirst, forKey: "junoThinkFirst") } }
    /// Check facts online when the Mac is online (search queries only). On by default.
    @Published var factCheck: Bool { didSet { d.set(factCheck, forKey: "junoFactCheck") } }
    /// When fact-check is on: "smart" (only when needed, the default) or "always".
    @Published var factCheckPolicy: String = UserDefaults.standard.string(forKey: "junoFactCheckPolicy") ?? "smart" {
        didSet { UserDefaults.standard.set(factCheckPolicy, forKey: "junoFactCheckPolicy") }
    }
    /// Settings > Online: tabs Juno may open in one request, and above how many she asks first.
    @Published var maxTabs: Int = (UserDefaults.standard.object(forKey: "junoMaxTabs") as? Int) ?? 15 {
        didSet { UserDefaults.standard.set(maxTabs, forKey: "junoMaxTabs") }
    }
    @Published var confirmTabs: Int = (UserDefaults.standard.object(forKey: "junoConfirmTabs") as? Int) ?? 10 {
        didSet { UserDefaults.standard.set(confirmTabs, forKey: "junoConfirmTabs") }
    }
    /// Settings > General: keep the engine loaded with the window closed (unload after N idle hours).
    @Published var keepReady: Bool = (UserDefaults.standard.object(forKey: "junoKeepReady") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(keepReady, forKey: "junoKeepReady") }
    }
    @Published var idleUnloadHours: Double = (UserDefaults.standard.object(forKey: "junoIdleUnloadHours") as? Double) ?? 2 {
        didSet { UserDefaults.standard.set(idleUnloadHours, forKey: "junoIdleUnloadHours") }
    }
    /// Orchestrator: auto (bring in a specialist's lens when it fits), ask first, or off.
    @Published var orchestrator: String = UserDefaults.standard.string(forKey: "junoOrchestrator") ?? "off" {
        didSet { UserDefaults.standard.set(orchestrator, forKey: "junoOrchestrator") }
    }
    /// Settings > Online picker: Smart / Always / Off.
    var factCheckChoice: String {
        get { factCheck ? factCheckPolicy : "off" }
        set { if newValue == "off" { factCheck = false } else { factCheckPolicy = newValue; factCheck = true } }
    }
    /// Show Juno's reasoning and activity in a panel on the Talk screen (and the note). Remembered.
    @Published var showThinking: Bool { didSet { d.set(showThinking, forKey: "junoShowThinking") } }
    /// Settings > Voice: how turn detection treats background sound, and how readily you can interrupt.
    @Published var noiseMode: String = UserDefaults.standard.string(forKey: "junoNoiseMode") ?? "music" {
        didSet { UserDefaults.standard.set(noiseMode, forKey: "junoNoiseMode") }
    }
    @Published var interruptSensitivity: Double = (UserDefaults.standard.object(forKey: "junoInterruptSens") as? Double) ?? 0.5 {
        didSet { UserDefaults.standard.set(interruptSensitivity, forKey: "junoInterruptSens") }
    }
    /// The model for typed Chat mode.
    @Published var chatModel: String = UserDefaults.standard.string(forKey: "junoChatModel") ?? "mlx-community/Qwen3-8B-4bit" {
        didSet { d.set(chatModel, forKey: "junoChatModel") }
    }
    /// Edited personality texts by id (only those the owner changed), plus the custom text.
    @Published private var edited: [String: String] { didSet { d.set(edited, forKey: "junoPersonalityTexts") } }

    init() {
        let savedVoice = Voices.valid(UserDefaults.standard.string(forKey: "junoVoice"))
        Self.migrateVoice(UserDefaults.standard, to: savedVoice)
        voice = savedVoice
        brain = Brain(rawValue: d.string(forKey: "junoBrain") ?? "") ?? .fast
        var e = d.dictionary(forKey: "junoPersonalityTexts") as? [String: String] ?? [:]
        // Migrate the single persona text from the previous version into "Custom" if the owner wrote one.
        if let old = d.string(forKey: "junoPersona"), !old.hasPrefix("You enjoy having a good conversation. Your name is"),
           e[Personas.customID] == nil {
            e[Personas.customID] = old
        }
        edited = e
        // Personalities are gone: an old saved choice is simply ignored (nothing else depends on it).
        d.removeObject(forKey: "junoPersonality")
        thinkFirst = d.bool(forKey: "junoThinkFirst")
        factCheck = (d.object(forKey: "junoFactCheck") == nil || d.bool(forKey: "junoFactCheck"))
        showThinking = d.bool(forKey: "junoShowThinking")
        // Leftovers from the earlier two-mode app (old mode, voice and persona keys).
        for old in ["junoPersona", "persona", "voice", "mode"] { d.removeObject(forKey: old) }
        AssistantName.current = assistantName
    }

    /// v0.10.1: an old saved voice (a Kokoro id such as af_heart, a Mac or pack voice) becomes Breeze (woman).
    /// The cleaned-up id is written first; only then are the old voice keys removed.
    static func migrateVoice(_ d: UserDefaults, to voice: String) {
        if d.string(forKey: "junoVoice") != voice {
            d.set(voice, forKey: "junoVoice")
        }
        guard d.string(forKey: "junoVoice") == voice else { return }
        for old in ["ariaVoice", "junoVoices.added"] where d.object(forKey: old) != nil { d.removeObject(forKey: old) }
    }

    func text(for id: String) -> String {
        if let t = edited[id] { return t }
        if id == Personas.customID { return Personas.customStarter }
        if let p = Personas.preset(id) { return p.text }
        return MainActor.assumeIsolated { Marketplace.shared.text(for: id) } ?? ""
    }
    func setText(_ t: String, for id: String) {
        if let p = Personas.preset(id), p.text == t { edited.removeValue(forKey: id) } else { edited[id] = t }
    }
    func isEdited(_ id: String) -> Bool { id != Personas.customID && edited[id] != nil }
    func reset(_ id: String) { edited.removeValue(forKey: id) }

    /// No persona text: the engine builds the one assistant's prompt from its name.
    var persona: String { "" }

    /// Settings the audio engine sends with each conversation.
    var engineConfig: [String: Any] {
        ["voice": voice, "persona": "", "personality": "",
         "personalityName": "",
         "think": thinkFirst, "web": factCheck, "showThinking": showThinking,
         "noise": noiseMode, "factcheck": factCheckPolicy, "maxtabs": maxTabs, "orch": orchestrator,
         "specialists": "", "confirmtabs": confirmTabs, "sens": (interruptSensitivity * 100).rounded() / 100,
         "temperature": 0.7, "topics": TopicMapStore.panelShowing]
    }
    /// Changes whenever engineConfig would change (for onChange).
    var engineConfigKey: String {
        "\(voice)|\(assistantName)|\(thinkFirst)|\(factCheck)|\(showThinking)|\(brain.rawValue)|\(personality)|\(noiseMode)|\(factCheckPolicy)|\(maxTabs)|\(orchestrator)|\(confirmTabs)|\(Int(interruptSensitivity * 100))"
    }

    @Published var globalHotkey: Bool = (UserDefaults.standard.object(forKey: "junoGlobalHotkey") == nil || UserDefaults.standard.bool(forKey: "junoGlobalHotkey")) {
        didSet { UserDefaults.standard.set(globalHotkey, forKey: "junoGlobalHotkey"); onUIPrefsChanged?() }
    }
    @Published var menuBarIcon: Bool = (UserDefaults.standard.object(forKey: "junoMenuBarIcon") == nil || UserDefaults.standard.bool(forKey: "junoMenuBarIcon")) {
        didSet { UserDefaults.standard.set(menuBarIcon, forKey: "junoMenuBarIcon"); onUIPrefsChanged?() }
    }
    var onUIPrefsChanged: (() -> Void)?
}
