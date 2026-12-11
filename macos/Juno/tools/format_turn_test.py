"""v0.11.1 formats: when the owner asks for a table (or a diagram, checklist...), does Juno show it and speak only a
short line about it?

    python format_turn_test.py --server <dir with juno_server.py> --resources <Juno.app/Contents/Resources> [--chat]

Starts its own engine (Gemma 4 E4B talker only, Breeze woman) with a scratch vault and support folder
(JUNO_SUPPORT_DIR), so the owner's notes, memory and caches are never touched. Types a few short turns, including
the owner's own words from 25 Nov ("Can you present it in a tabular format in chat?"), and checks per turn:
  - shown:  the kinds of the blocks put on screen ("display" events; in --chat, also Markdown tables in the text)
  - said:   what was spoken (voice) or written (chat), and whether a table row ("| ... |") leaked into it
GPU use: one small talker, about 5 short turns. Run with the owner's OK if Juno is in use.
"""
from __future__ import annotations

import argparse
import asyncio
import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

TURNS_OWNER = [
    # v0.12.1: the owner's models (Qwen3 4B talker, Qwen3 8B thinker, Breeze man), a follow-up table and depth.
    ("What are the main differences between the 8th, 10th and 12th houses in Vedic astrology?", None),
    ("Can you put that in a table?", "table"),
    ("Put Mercury, Venus, Earth and Mars in a table with their distance from the Sun and number of moons.", "table"),
    ("What's the capital of France?", None),
    ("Explain in depth how the 2008 financial crisis happened, step by step.", None),
]

TURNS_DEPTH = [
    ("Explain in depth how the 2008 financial crisis happened, step by step.", "markdown"),
    ("Can you elaborate more on what the 12th house means in Vedic astrology?", "markdown"),
    ("Can you put that in a table?", "table"),
    ("What's the capital of France?", None),
]

TURNS = [
    ("Put Mercury, Venus, Earth and Mars in a table with their distance from the Sun and number of moons.", "table"),
    ("What are the three primary colours and the three secondary colours?", None),
    ("Can you present it in a tabular format in chat?", "table"),
    ("Draw a flowchart of how to make a cup of tea.", "mermaid"),
    ("Make me a checklist for moving house.", "markdown"),
]


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--server", required=True)
    ap.add_argument("--resources", required=True)
    ap.add_argument("--python", default=str(Path.home() / "Library/Application Support/Juno/venv-smart/bin/python"))
    ap.add_argument("--chat", action="store_true")
    ap.add_argument("--max-wait", type=float, default=150.0)
    ap.add_argument("--out", default="")
    ap.add_argument("--llm", default="mlx-community/gemma-4-e4b-it-4bit")
    ap.add_argument("--thinker", default="")
    ap.add_argument("--voice", default="breeze:female")
    ap.add_argument("--owner", action="store_true", help="the owner's turns (follow-up table, depth, short)")
    a = ap.parse_args()

    scratch = Path(tempfile.mkdtemp(prefix="juno-format-"))
    (scratch / "vault").mkdir()
    (scratch / "support").mkdir()
    env = dict(os.environ, JUNO_SUPPORT_DIR=str(scratch / "support"), HF_HUB_OFFLINE="1", PYTHONUNBUFFERED="1")
    cmd = [a.python, "-u", "-s", str(Path(a.server) / "juno_server.py"), "--vault", str(scratch / "vault"),
           "--ui-dir", str(Path(a.resources) / "ui"), "--parent-pid", str(os.getpid()),
           "--llm", a.llm, "--voice", a.voice, "--text-prompt", "",
           "--name", "Juno"] + (["--chat"] if a.chat else []) + (["--thinker", a.thinker] if a.thinker else [])
    proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                            env=env, cwd=a.server)
    lines: list[tuple[float, str]] = []

    def reader() -> None:
        for ln in proc.stdout:
            lines.append((time.monotonic(), ln.rstrip()))
    threading.Thread(target=reader, daemon=True).start()
    try:
        port = None
        while port is None:
            if proc.poll() is not None:
                sys.exit("engine exited:\n" + "\n".join(x for _, x in lines[-30:]))
            for _, ln in lines:
                if ln.startswith("JUNO_READY "):
                    port = int(ln.split()[1])
            time.sleep(0.2)
        results = asyncio.run(drive(port, lines, a))
        ok = sum(r["pass"] for r in results)
        print(f"{ok}/{len(results)} turns as expected")
        notes = sorted((scratch / "vault").rglob("*.md"))
        print("vault notes:", [str(n) for n in notes])
        if a.out:
            Path(a.out).write_text(json.dumps(results, indent=1))
        (scratch / "engine.log").write_text("\n".join(x for _, x in lines))
        print("engine log:", scratch / "engine.log")
    finally:
        proc.terminate()
        try:
            proc.wait(15)
        except subprocess.TimeoutExpired:
            proc.kill()


async def drive(port: int, lines: list, a) -> list:
    import aiohttp
    async with aiohttp.ClientSession() as http:
        async with http.ws_connect(f"http://127.0.0.1:{port}/api/chat?voice={a.voice}", max_msg_size=0) as ws:
            state = {"s": "", "said": [], "events": []}

            async def pump() -> None:
                async for m in ws:
                    if m.type != aiohttp.WSMsgType.BINARY or not m.data:
                        continue
                    k, body = m.data[0], m.data[1:]
                    if k == 7:
                        state["s"] = body.decode()
                    elif k == 2:
                        state["said"].append(body.decode(errors="replace"))
                    elif k == 9:
                        try:
                            state["events"].append(json.loads(body.decode()))
                        except ValueError:
                            pass
            task = asyncio.create_task(pump())
            await asyncio.sleep(8)
            out = []
            for prompt, want in (TURNS_DEPTH if os.environ.get("DEPTH") else TURNS_OWNER if a.owner else TURNS):
                n0 = len(lines)
                state["said"].clear()
                state["events"].clear()
                t0 = time.monotonic()
                await ws.send_str(json.dumps({"type": "say", "text": prompt}))
                await asyncio.sleep(0.5)
                while time.monotonic() - t0 < a.max_wait:
                    if any(x.startswith("JUNO_LATENCY") for _, x in lines[n0:]) and state["s"] == "listening":
                        break
                    await asyncio.sleep(0.2)
                await asyncio.sleep(0.5)
                said = "".join(state["said"]).strip()
                shown = [e.get("kind") for e in state["events"] if e.get("t") == "display"]
                if a.chat and re.search(r"^\s*\|.*\|\s*$", said, re.M):
                    shown.append("table (in text)")
                leaked = (not a.chat) and bool(re.search(r"\|\s*\w+\s*\|", said))
                passed = (want is None or any(want in s for s in shown)) and not leaked
                bodies = [e.get("body", "") for e in state["events"] if e.get("t") == "display"]
                lat = [x for _, x in lines[n0:] if x.startswith("JUNO_LATENCY")]
                r = {"prompt": prompt, "said_words": len(said.split()), "shown_chars": sum(map(len, bodies)),
                     "shown_bodies": [b[:1500] for b in bodies], "latency": lat[-1][:400] if lat else "", "want": want, "shown": shown, "leaked_cells": leaked, "pass": passed,
                     "said": said[:900], "total_s": round(time.monotonic() - t0, 1),
                     "engine": [x for _, x in lines[n0:] if x.startswith(("JUNO_FORMAT", "JUNO_DISPLAY", "JUNO_ROUTE",
                                                                           "JUNO_TOOLCALL", "JUNO_ERROR", "JUNO_STATUS Thinker"))]}
                print(("PASS " if passed else "FAIL ") + f"{prompt[:60]!r} shown={shown} ({r['shown_chars']} chars) said={r['said_words']} words leaked={leaked}\n   said: {said[:300]!r}\n   {r['latency'][:160]}\n   route: {[e for e in r['engine'] if 'ROUTE' in e or 'FORMAT' in e][:3]}",
                      flush=True)
                out.append(r)
                await asyncio.sleep(1.0)
            task.cancel()
            return out


if __name__ == "__main__":
    main()
