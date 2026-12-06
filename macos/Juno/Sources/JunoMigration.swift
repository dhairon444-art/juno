import Foundation

/// Where Juno keeps its files, and the one-time move of the files the app kept before it was renamed.
///
/// Each move is a rename on the same volume (instant, nothing copied), followed by a relative symlink at the
/// old path, so anything that still points there (the Python venv's scripts, older notes) keeps working.
/// Nothing is ever deleted. The old names below are the only places they appear in the code.
enum JunoPaths {
    static let appName = "Juno"

    /// The user's home, or a test home given with JUNO_HOME (migration tests run on a copy).
    static var home: URL {
        if let h = ProcessInfo.processInfo.environment["JUNO_HOME"], !h.isEmpty { return URL(fileURLWithPath: h, isDirectory: true) }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    /// ~/Library/Application Support/Juno (JUNO_SUPPORT_DIR for tests).
    static var support: URL {
        if let d = ProcessInfo.processInfo.environment["JUNO_SUPPORT_DIR"], !d.isEmpty { return URL(fileURLWithPath: d, isDirectory: true) }
        return resolved(legacyMoves[0])
    }
    static var logs: URL { resolved(legacyMoves[1]) }
    static var caches: URL { resolved(legacyMoves[2]) }
    static var exports: URL { resolved(legacyMoves[3]) }
    static func support(_ name: String, isDirectory: Bool = false) -> URL { support.appendingPathComponent(name, isDirectory: isDirectory) }

    /// The engine's Python (the venv lives in the support folder; build.sh bakes the same path into Info.plist).
    static var python: String {
        let p = support.appendingPathComponent("venv-smart/bin/python").path
        if FileManager.default.fileExists(atPath: p) { return p }
        if let b = Bundle.main.object(forInfoDictionaryKey: "JunoPythonPath") as? String, !b.isEmpty, !b.hasPrefix("__"),
           FileManager.default.fileExists(atPath: (b as NSString).expandingTildeInPath) {
            return (b as NSString).expandingTildeInPath
        }
        return p
    }

    /// (parent folder, old name, new name). legacy Air path - keep: the folders the app used while it was called Air.
    static let legacyMoves: [(parent: String, old: String, new: String)] = [
        ("Library/Application Support", "Air", "Juno"),
        ("Library/Logs", "Air", "Juno"),
        ("Library/Caches", "Air", "Juno"),
        ("Documents", "Air Exports", "Juno Exports"),
    ]

    /// Juno's folder; the old one only if the move hasn't happened yet (a build that isn't installed).
    private static func resolved(_ m: (parent: String, old: String, new: String)) -> URL {
        let base = home.appendingPathComponent(m.parent, isDirectory: true)
        let new = base.appendingPathComponent(m.new, isDirectory: true)
        let old = base.appendingPathComponent(m.old, isDirectory: true)   // legacy Air path - keep
        let fm = FileManager.default
        return !fm.fileExists(atPath: new.path) && fm.fileExists(atPath: old.path) ? old : new
    }

    /// Only the installed app (in /Applications) moves real data; test builds do it only under a test JUNO_HOME.
    static var installed: Bool { Bundle.main.bundlePath.hasPrefix("/Applications/") }
    static var mayMigrate: Bool { ProcessInfo.processInfo.environment["JUNO_HOME"] != nil || installed }

    /// Every filesystem step runs independently off the startup thread. A slow provider cannot hold
    /// up the UI or the other steps. Do not cancel an in-flight atomic rename between move and alias.
    static func migrateInBackground() {
        guard mayMigrate else { return }
        for m in legacyMoves where m.parent != "Documents" {
            let progress = MigrationProgress()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                if !progress.finished {
                    FileHandle.standardError.write(Data("Juno migration: \(m.parent)/\(m.old) exceeded 2 seconds; startup continues independently.\n".utf8))
                }
            }
            DispatchQueue(label: "local.personaplex.juno.migration.\(m.parent)", qos: .utility).async {
                let lines = migrateStep(m)
                progress.finish()
                writeMigrationLog(lines)
            }
        }
    }

    private final class MigrationProgress: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        var finished: Bool { lock.lock(); defer { lock.unlock() }; return done }
        func finish() { lock.lock(); done = true; lock.unlock() }
    }

    /// Explicit test/maintenance hook only; ordinary startup never waits for these operations.
    @discardableResult
    static func migrate() -> [String] {
        guard mayMigrate else { return ["skipped: not the installed app and no test JUNO_HOME"] }
        let lines = legacyMoves.flatMap { migrateStep($0) }
        writeMigrationLog(lines)
        return lines
    }

    private static func migrateStep(_ m: (parent: String, old: String, new: String)) -> [String] {
        // Documents may be managed by iCloud/File Provider. Keep using the existing export folder;
        // even a metadata probe or rename here can hang. No automatic migration touches Documents.
        guard m.parent != "Documents" else {
            return ["Documents/Air Exports: deferred; existing folder remains available through legacy fallback"]
        }
        let fm = FileManager.default
        let base = home.appendingPathComponent(m.parent, isDirectory: true)
        let old = base.appendingPathComponent(m.old, isDirectory: true)
        let new = base.appendingPathComponent(m.new, isDirectory: true)
        let what = "\(m.parent)/\(m.old)"
        let oldIsLink = (try? fm.destinationOfSymbolicLink(atPath: old.path)) != nil
        guard fm.fileExists(atPath: old.path), !oldIsLink else { return [] }
        guard !fm.fileExists(atPath: new.path) else {
            return ["\(what): both old and new folders exist; left both untouched, using \(m.new)"]
        }
        do {
            try fm.moveItem(at: old, to: new)
            do {
                try fm.createSymbolicLink(atPath: old.path, withDestinationPath: m.new)
                return ["\(what): moved to \(m.new), left a link at the old path"]
            } catch {
                try? fm.moveItem(at: new, to: old)
                return ["\(what): couldn't create the link (\(error.localizedDescription)); moved back"]
            }
        } catch {
            return ["\(what): couldn't move (\(error.localizedDescription))"]
        }
    }

    private static let migrationLogLock = NSLock()
    private static func writeMigrationLog(_ lines: [String]) {
        guard !lines.isEmpty else { return }
        migrationLogLock.lock(); defer { migrationLogLock.unlock() }
        let line = lines.map { "\(Date()) \($0)" }.joined(separator: "\n") + "\n"
        let f = support.appendingPathComponent("migration.log")
        if let h = try? FileHandle(forWritingTo: f) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? line.write(to: f, atomically: true, encoding: .utf8) }
    }

}

/// Settings from before the rename: the old app's domain and key names become Juno's. The old values are
/// copied, never removed.
enum DefaultsMigration {
    static let legacyDomain = "local.personaplex.air"   // legacy Air path - keep: the old app's settings domain
    static let doneKey = "junoDefaultsMigrated"

    /// Old key prefixes (legacy Air path - keep) to Juno's: e.g. the old "…Theme" key becomes "junoTheme".
    static func renamed(_ key: String) -> String {
        for (old, new) in [("aria", "juno"), ("air", "juno"), ("Aria", "Juno"), ("Air", "Juno")] where key.hasPrefix(old) {
            let rest = key.dropFirst(old.count)
            if let c = rest.first, c.isUppercase || c == "." { return new + rest }
        }
        return key
    }

    static func run(_ d: UserDefaults = .standard) {
        let me = Bundle.main.bundleIdentifier ?? legacyDomain
        guard JunoPaths.installed else {
            // A build that isn't installed: read the old settings under Juno's names in memory only; write nothing.
            var mapped: [String: Any] = [:]
            for src in [d.persistentDomain(forName: legacyDomain) ?? [:], d.persistentDomain(forName: me) ?? [:]] {
                for (k, v) in src { mapped[renamed(k)] = v }
            }
            d.register(defaults: mapped)
            return
        }
        guard !d.bool(forKey: doneKey) else { return }
        let mine = d.persistentDomain(forName: me) ?? [:]
        var source = mine
        if me != legacyDomain, let old = d.persistentDomain(forName: legacyDomain) {
            for (k, v) in old where source[k] == nil { source[k] = v }
        }
        for (k, v) in source {
            let nk = renamed(k)
            if mine[nk] == nil { d.set(v, forKey: nk) }
        }
        d.set(true, forKey: doneKey)
    }
}
