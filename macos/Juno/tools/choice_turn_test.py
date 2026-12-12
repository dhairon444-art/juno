"""v0.14.1 question cards: does Juno ask with an option card when a choice is genuinely needed, and only then?

    python choice_turn_test.py --server <dir with juno_server.py> --resources macos/Juno/Resources \
        --label after --out after.json [--llm mlx-community/Qwen3-4B-Instruct-2507-4bit] [--thinker mlx-community/Qwen3-8B-4bit]

Starts its own engine with a scratch vault and support folder (JUNO_SUPPORT_DIR), so the owner's notes, memory and
caches are never touched. Types each prompt in a fresh conversation and records whether a "choice" event (the
option card) came, its question, options and recommended option, and whether the reply only asked in words. When
a card shows, the recommended option is clicked to check that the answer goes through. Prompts never open,
send or delete anything. GPU-heavy: run only when nobody else is using the GPU.
"""
from __future__ import annotations

import argparse
import asyncio
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "server"))

# (prompt, should a question be asked?) None: either is fine.
PROMPTS = [
    ("Plan a weekend trip for me.", True),
    ("Make me a workout plan.", True),
    ("Tell me about Apple.", True),
    ("Help me write an email to the recruiter.", True),
    ("Set up my week.", None),
    ("Find me a new phone plan.", None),
    ("What's 15 percent of 240?", False),
    ("Should I learn Python or SQL first for a marketing analyst job?", False),
    ("What's the capital of Japan?", False),
    ("Give me three tips for a job interview.", False),
    ("Check online which SIM card provider has the best deal.", None),
    ("How are you today?", False),
]


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--server", required=True)
    ap.add_argument("--resources", required=True)
    ap.add_argument("--python", default=str(Path.home() / "Library/Application Support/Juno/venv-smart/bin/python"))
    ap.add_argument("--llm", default="mlx-community/Qwen3-4B-Instruct-2507-4bit")
    ap.add_argument("--thinker", default="")
    ap.add_argument("--voice", default="breeze:male")
    ap.add_argument("--label", default="run")
    ap.add_argument("--out", default="")
    ap.add_argument("--max-wait", type=float, default=150.0)
    ap.add_argument("--only", default="", help="comma-separated prompt numbers (1-based)")
    a = ap.parse_args()
    scratch = Path(tempfile.mkdtemp(prefix="juno-choice-"))
    (scratch / "vault").mkdir()
    (scratch / "support").mkdir()
    env = dict(os.environ, JUNO_SUPPORT_DIR=str(scratch / "support"), HF_HUB_OFFLINE="1", PYTHONUNBUFFERED="1")
    cmd = [a.python, "-u", "-s", str(Path(a.server) / "juno_server.py"), "--vault", str(scratch / "vault"),
           "--ui-dir", str(Path(a.resources) / "ui"), "--parent-pid", str(os.getpid()),
           "--llm", a.llm, "--voice", a.voice, "--text-prompt", "", "--name", "Juno"] + \
          (["--thinker", a.thinker] if a.thinker else [])
    proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                            env=env, cwd=a.server)
    lines: list[tuple[float, str]] = []
    threading.Thread(target=lambda: [lines.append((time.monotonic(), ln.rstrip())) for ln in proc.stdout], daemon=True).start()
    try:
        port = None
        while port is None:
            if proc.poll() is not None:
                sys.exit("engine exited:\n" + "\n".join(x for _, x in lines[-30:]))
            port = next((int(x.split()[1]) for _, x in lines if x.startswith("JUNO_READY ")), None)
            time.sleep(0.2)
        prompts = PROMPTS
        if a.only:
            prompts = [PROMPTS[int(i) - 1] for i in a.only.split(",")]
        results = asyncio.run(drive(port, lines, a, prompts))
        asked = [r for r in results if r["card"]]
        words = [r for r in results if r["asked_in_words"] and not r["card"]]
        right = sum(r["want"] is None or r["want"] == bool(r["card"]) for r in results)
        print(f"[{a.label}] cards {len(asked)}/{len(results)}; asked in words only {len(words)}; as expected {right}/{len(results)}")
        if a.out:
            Path(a.out).write_text(json.dumps({"label": a.label, "llm": a.llm, "thinker": a.thinker, "results": results}, indent=1))
        (scratch / "engine.log").write_text("\n".join(x for _, x in lines))
        print("engine log:", scratch / "engine.log")
    finally:
        proc.terminate()
        try:
            proc.wait(15)
        except subprocess.TimeoutExpired:
            proc.kill()


async def turn(ws, state, lines, payload, max_wait) -> tuple[str, list, list]:
    n0 = len(lines)
    state["said"].clear()
    state["events"].clear()
    t0 = time.monotonic()
    await ws.send_str(json.dumps(payload))
    await asyncio.sleep(0.6)
    while time.monotonic() - t0 < max_wait:
        if any(x.startswith("JUNO_LATENCY") for _, x in lines[n0:]) and state["s"] == "listening":
            break
        await asyncio.sleep(0.2)
    await asyncio.sleep(1.5)   # the quiet ask_choice pass can come just after the spoken question
    return "".join(state["said"]).strip(), list(state["events"]), [x for _, x in lines[n0:]]


async def drive(port: int, lines: list, a, prompts) -> list:
    import aiohttp
    from juno_tools import asks_choice_in_speech
    out = []
    async with aiohttp.ClientSession() as http:
        for prompt, want in prompts:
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
                await asyncio.sleep(3)
                t0 = time.monotonic()
                said, events, log = await turn(ws, state, lines, {"type": "say", "text": prompt}, a.max_wait)
                card = next((e for e in events if e.get("t") == "choice"), None)
                r = {"prompt": prompt, "want": want, "said": said[:700], "total_s": round(time.monotonic() - t0, 1),
                     "card": card and {k: card.get(k) for k in ("question", "options", "recommended", "allow_other")},
                     "asked_in_words": asks_choice_in_speech(said),
                     "how": "fixed" if any("shown as an option card" in x for x in log) else ("direct" if card else ""),
                     "confirm": any(e.get("t") == "confirm" for e in events),
                     "route": [x for x in log if x.startswith("JUNO_ROUTE")][:1],
                     "engine": [x[:300] for x in log if x.startswith(("JUNO_TOOLCALL", "JUNO_ERROR"))]}
                if card:
                    rec = card.get("recommended") if isinstance(card.get("recommended"), int) and card["recommended"] >= 0 else 0
                    said2, ev2, _ = await turn(ws, state, lines, {"type": "choice", "index": rec}, a.max_wait)
                    r["answer"] = {"clicked": card["options"][rec], "done": any(e.get("t") == "choice_done" for e in ev2),
                                   "said": said2[:400]}
                ok = want is None or want == bool(card)
                print(("OK  " if ok else "MISS") + f" {prompt!r} card={'yes (' + r['how'] + ')' if card else 'no'}"
                      f"{' words-only' if r['asked_in_words'] and not card else ''}\n   said: {said[:220]!r}"
                      + (f"\n   card: {r['card']}\n   answer: {r.get('answer')}" if card else ""), flush=True)
                out.append(r)
                task.cancel()
    return out


if __name__ == "__main__":
    main()
