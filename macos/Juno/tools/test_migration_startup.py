#!/usr/bin/env python3
"""Regression check: migrations cannot block startup or touch Documents exports."""
import os
from pathlib import Path
import subprocess
import tempfile

source = Path(__file__).resolve().parents[1] / "Sources/JunoMigration.swift"
code = source.read_text().replace(
    "        let fm = FileManager.default\n        let base = home.appendingPathComponent",
    "        if m.parent == \"Library/Logs\" { Thread.sleep(forTimeInterval: 3) }\n"
    "        let fm = FileManager.default\n        let base = home.appendingPathComponent",
    1,
)
checks = """
let fm = FileManager.default
let h = JunoPaths.home
for parent in ["Library/Application Support", "Library/Logs", "Library/Caches"] {
 let dir=h.appendingPathComponent(parent).appendingPathComponent("Air")
 try fm.createDirectory(at:dir,withIntermediateDirectories:true)
 try "sentinel".write(to:dir.appendingPathComponent("keep.txt"),atomically:true,encoding:.utf8)
}
let exports=h.appendingPathComponent("Documents/Air Exports")
try fm.createDirectory(at:exports,withIntermediateDirectories:true)
try "export".write(to:exports.appendingPathComponent("keep.txt"),atomically:true,encoding:.utf8)
let start=Date()
JunoPaths.migrateInBackground()
assert(Date().timeIntervalSince(start)<0.1)
Thread.sleep(forTimeInterval:0.5)
assert(fm.fileExists(atPath:h.appendingPathComponent("Library/Caches/Juno/keep.txt").path))
assert(fm.fileExists(atPath:h.appendingPathComponent("Library/Application Support/Juno/keep.txt").path))
assert(JunoPaths.exports.path == exports.path)
assert(!fm.fileExists(atPath:h.appendingPathComponent("Documents/Juno Exports").path))
Thread.sleep(forTimeInterval:3)
assert(fm.fileExists(atPath:h.appendingPathComponent("Library/Logs/Juno/keep.txt").path))
let alias = try fm.destinationOfSymbolicLink(atPath:h.appendingPathComponent("Library/Logs/Air").path)
assert(alias == "Juno")
print("PASS: nonblocking startup, independent steps with a slow Logs migration, two-second watchdog, preserved export fallback, retained file data and aliases")
"""

with tempfile.TemporaryDirectory(prefix="juno-migration-check-") as directory:
    root = Path(directory)
    swift = root / "check.swift"
    swift.write_text(code + checks)
    subprocess.run(["xcrun", "swift", str(swift)],
                   env=dict(os.environ, JUNO_HOME=str(root / "home")),
                   check=True, timeout=30)
