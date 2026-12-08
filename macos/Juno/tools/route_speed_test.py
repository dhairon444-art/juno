"""v0.10 speed check: 10 mixed typed prompts through a real engine, before and after the orchestrator.

    python route_speed_test.py --server <dir with juno_server.py> --resources <Juno.app/Contents/Resources> \
        --label after --out after.json

Starts its own engine (the owner's brains: Gemma 4 E4B talker, Qwen3.5 9B thinker, Breeze woman) with a scratch
vault and a scratch support folder (JUNO_SUPPORT_DIR), so the owner's notes and prompt caches are never touched.
Waits until startup work has gone quiet, then types each prompt and reads the engine's own LATENCY / TIMING /
ROUTE lines: "first audio" is from the moment the typed turn arrives to the first audio of the answer (a spoken
turn adds ~0.3 s of speech recognition and the end-of-speech pause). Reminders and Calendar need the app, so
they are not in this set. GPU-heavy (~14 GB with the thinker): run with Juno quit.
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

PROMPTS = [
    "What's the capital of Peru?",
    "Hi Juno, how's your day going?",
    "How tall is Mount Everest?",
    "Why is the sky blue?",
    "What does LLM stand for?",
    "Tell me a fun fact about octopuses.",
    "What's 15 percent of 240?",
    "Compare Notion and Obsidian for a student.",
    "Help me plan a 3-day trip to Tokyo on a budget.",
    "Should I quit my job to freelance full time?",
]


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--server", required=True)
    ap.add_argument("--resources", required=True)
    ap.add_argument("--python", default=str(Path.home() / "Library/Application Support/Juno/venv-smart/bin/python"))
    ap.add_argument("--label", default="run")
    ap.add_argument("--out", default="")
    ap.add_argument("--settle", type=float, default=10.0, help="seconds of quiet engine output before the first prompt")
    ap.add_argument("--max-wait", type=float, default=240.0)
    ap.add_argument("--prompts", type=int, default=len(PROMPTS))
    a = ap.parse_args()

    scratch = Path(tempfile.mkdtemp(prefix="juno-speed-"))
    (scratch / "vault").mkdir()
    (scratch / "support").mkdir()
    env = dict(os.environ, JUNO_SUPPORT_DIR=str(scratch / "support"), HF_HUB_OFFLINE="1", PYTHONUNBUFFERED="1")
    cmd = [a.python, "-u", "-s", str(Path(a.server) / "juno_server.py"), "--vault", str(scratch / "vault"),
           "--ui-dir", str(Path(a.resources) / "ui"), "--parent-pid", str(os.getpid()),
           "--llm", "mlx-community/gemma-4-e4b-it-4bit", "--voice", "breeze:female", "--text-prompt", "",
           "--name", "Juno", "--thinker", "mlx-community/Qwen3.5-9B-4bit"]
    proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=env, cwd=a.server)
    lines: list[tuple[float, str]] = []
    t_start = time.monotonic()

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
        ready_s = time.monotonic() - t_start
        results = asyncio.run(drive(port, lines, a, t_start))
        report = {"label": a.label, "ready_s": round(ready_s, 1), "turns": results,
                  "startup": [x for _, x in lines if x.startswith(("JUNO_MEMORY", "JUNO_STATUS Thinker", "JUNO_STATUS Qwen",
                                                                   "JUNO_STATUS System prompt"))]}
        fa = [r["first_audio_s"] for r in results if r.get("first_audio_s") is not None]
        quick = [r["first_audio_s"] for r in results if r.get("route", "").startswith("talker") and r.get("first_audio_s") is not None]
        report["median_first_audio_s"] = round(sorted(fa)[len(fa) // 2], 2) if fa else None
        report["median_quick_first_audio_s"] = round(sorted(quick)[len(quick) // 2], 2) if quick else None
        print(json.dumps(report, indent=1))
        if a.out:
            Path(a.out).write_text(json.dumps(report, indent=1))
    finally:
        proc.terminate()
        try:
            proc.wait(15)
        except subprocess.TimeoutExpired:
            proc.kill()


async def drive(port: int, lines: list, a, t_start: float) -> list[dict]:
    import aiohttp
    async with aiohttp.ClientSession() as http:
        async with http.ws_connect(f"http://127.0.0.1:{port}/api/chat?voice=breeze:female", max_msg_size=0) as ws:
            state = {"s": ""}

            async def pump() -> None:
                async for m in ws:
                    if m.type == aiohttp.WSMsgType.BINARY and m.data and m.data[0] == 7:
                        state["s"] = m.data[1:].decode()
            pump_task = asyncio.create_task(pump())
            # Startup work (priming, a background thinker prime) must be over: wait for quiet output.
            t_limit = time.monotonic() + a.max_wait
            while time.monotonic() < t_limit:
                last = lines[-1][0] if lines else t_start
                if time.monotonic() - last > a.settle:
                    break
                await asyncio.sleep(0.5)
            out = []
            for p in PROMPTS[: a.prompts]:
                n0 = len(lines)
                t0 = time.monotonic()
                await ws.send_str(json.dumps({"type": "say", "text": p}))
                lat = None
                while time.monotonic() - t0 < a.max_wait:
                    new = [x for _, x in lines[n0:]]
                    if any(x.startswith("JUNO_LATENCY") for x in new) and state["s"] == "listening":
                        break
                    await asyncio.sleep(0.2)
                new = [x for _, x in lines[n0:]]
                for x in new:
                    m = re.search(r"end-of-speech to first audio ([\d.]+)s", x)
                    if m:
                        lat = float(m.group(1))
                route = next((x.split(" ", 1)[1] for x in new if x.startswith("JUNO_ROUTE")), "talker (no thinker route line)")
                timing = next((x for x in new if x.startswith("JUNO_TIMING")), "")
                out.append({"prompt": p, "route": route, "first_audio_s": lat, "done_s": round(time.monotonic() - t0, 1),
                            "timing": timing, "latency": next((x for x in new if x.startswith("JUNO_LATENCY")), "")})
                print(f"{lat if lat is not None else -1:6.2f}s  {route[:70]}", flush=True)
                await asyncio.sleep(1.0)
            pump_task.cancel()
            return out


if __name__ == "__main__":
    main()
