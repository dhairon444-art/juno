#!/usr/bin/env python3
"""Live check (GPU, ~3 min, one engine at a time; quit Juno first): the thinker's prompt cache survives a change.

Qwen3.5's cache can't be trimmed back, so before v0.9.1 a saved cache that matched only part of the new prompt was
loaded and then thrown away, and the thinker re-read all ~8k tokens (53 s on the 9B) after every new day, finished
session or reload after the idle unload. Now it keeps a checkpoint before the date and memory.

Run 1 primes from nothing (scratch vault, cache and support folders) and must save the checkpoint too.
Then the profile changes (as after a conversation). Run 2 must load the checkpoint and re-read only the tail.

Run: <juno venv python> macos/Juno/tools/test_thinker_cache.py [--thinker mlx-community/Qwen3.5-9B-4bit]
"""
from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
SERVER = HERE.parent / "server" / "juno_server.py"
UI = HERE.parent / "Resources" / "ui"


def run(a, vault: Path, cache: Path, support: Path) -> list[str]:
    env = dict(os.environ, JUNO_SUPPORT_DIR=str(support), JUNO_PROMPT_CACHE_DIR=str(cache), HF_HUB_OFFLINE="1",
               JUNO_THINKER_IDLE_S="0")
    cmd = [sys.executable, "-u", str(SERVER), "--vault", str(vault), "--ui-dir", str(UI), "--llm", a.llm,
           "--thinker", a.thinker, "--voice", a.voice]
    p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=env)
    lines, t0 = [], time.time()
    try:
        for line in p.stdout:
            line = line.rstrip()
            if line.startswith("JUNO_"):
                lines.append(line)
                print("   ", line[:160], flush=True)
            if re.search(r"\(4-bit\) primed|thinker not loaded|background job failed", line) or time.time() - t0 > 600:
                break
    finally:
        p.terminate()
        try:
            p.wait(20)
        except subprocess.TimeoutExpired:
            p.kill()
    return lines


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--llm", default="mlx-community/gemma-4-e4b-it-4bit")
    ap.add_argument("--thinker", default="mlx-community/Qwen3.5-9B-4bit")
    ap.add_argument("--voice", default="ming:US_Emma")
    a = ap.parse_args()
    vault, cache, support = (Path(tempfile.mkdtemp(prefix=f"juno-tc-{n}-")) for n in ("vault", "cache", "support"))
    fails = 0

    def check(ok: bool, what: str) -> None:
        nonlocal fails
        print(("PASS " if ok else "FAIL ") + what, flush=True)
        fails += 0 if ok else 1

    print("==> run 1: cold")
    l1 = run(a, vault, cache, support)
    primed = [x for x in l1 if "primed (" in x and "new)" in x]
    check(bool(primed), "the thinker primed")
    think_files = sorted(cache.glob("think-*.safetensors"))
    check(len(think_files) >= 2, f"checkpoint and full cache saved ({len(think_files)} thinker files)")

    prof = next(vault.rglob("Profile.md"), None)
    check(prof is not None, "the vault has a Profile.md")
    if prof is None:
        return 1
    txt = prof.read_text(encoding="utf-8")
    txt = re.sub(r"(## About me\n)", r"\1- Drinks green tea in the afternoon\n", txt, count=1) if "## About me" in txt \
        else txt + "\n## About me\n- Drinks green tea in the afternoon\n"
    prof.write_text(txt, encoding="utf-8")

    print("==> run 2: after a profile change")
    l2 = run(a, vault, cache, support)
    loaded = [x for x in l2 if "Prompt cache loaded from disk" in x]
    m = re.search(r"Qwen3\.5[^\n]*primed \((\d+) tokens, (\d+) new\) in ([\d.]+)s", "\n".join(l2))
    check(len(loaded) >= 2, "talker and thinker both loaded a saved cache")
    check(bool(m) and int(m.group(2)) < int(m.group(1)) // 2,
          f"the thinker re-read only the tail ({m.group(2) if m else '?'} of {m.group(1) if m else '?'} tokens"
          f" in {m.group(3) if m else '?'} s)")
    print("ALL PASSED" if not fails else f"{fails} FAILED")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
