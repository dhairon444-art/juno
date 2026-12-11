"""v0.10.2 web questions: does Juno really search, cite what it found, and how fast is it?

    python web_turn_test.py --server <dir with juno_server.py> --resources <Juno.app/Contents/Resources> \
        --label after --out after.json [--thinker mlx-community/Qwen3.5-9B-4bit]

Starts its own engine (Gemma 4 E4B talker, the thinker given, Breeze woman) with a scratch vault and a scratch
support folder (JUNO_SUPPORT_DIR), so the owner's notes, memory and prompt caches are never touched. Types 8
real-style web questions (the owner's SIM card one first) and checks, per question:
  - searched: a web tool (web_search, research, web_search_and_open, read_page) really ran
  - sources:  the turn showed sources (the "sources" event) and the spoken answer names one of the sites
  - first audio: typed turn arrives -> first audio (the "checking" line; target about 1 s)
  - answer: first audio of the answer itself, after the search; total: until Juno is listening again
Then two thinker turns ("think it through") to time the thinker path with the history these turns built up,
and one comparison after the thinker is awake (it weighs the compact results). The SIM question is the
owner's exact words; the second one is how it was said in the session that stalled.
GPU-heavy (~14 GB with the thinker): run with Juno quit. Needs the network (real searches, rate-limited
by the engine's own search budget; one question at a time).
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

WEB_QUESTIONS = [
    "Check online which SIM card provider has the best deal, with a number of my choice.",
    "Just go on the web and check which SIM card product is giving the best deal.",
    "What's the cheapest Optus or Telstra prepaid plan right now?",
    "How much does a MacBook Air M4 cost in Australia?",
    "What are today's top news headlines in Australia?",
    "Look up the weather in Sydney tomorrow.",
    "Find a good cafe near Concord, Sydney that's open now.",
    "Which is cheaper this week for groceries, Coles or Woolworths?",
]
THINKER_TURNS = [
    "Think it through: should I take a cheap prepaid SIM or stay on a postpaid plan if I mostly use data?",
    "Think it through: is it worth porting my number to a new provider, given what you found?",
]
AFTER_WAKE = "Compare Kogan Mobile and Boost prepaid SIM deals: which is the better value?"
WEB_TOOL = re.compile(r"^JUNO_TOOLCALL (web_search|research|web_search_and_open|read_page) ")


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--server", required=True)
    ap.add_argument("--resources", required=True)
    ap.add_argument("--python", default=str(Path.home() / "Library/Application Support/Juno/venv-smart/bin/python"))
    ap.add_argument("--thinker", default="mlx-community/Qwen3.5-9B-4bit")
    ap.add_argument("--label", default="run")
    ap.add_argument("--out", default="")
    ap.add_argument("--settle", type=float, default=10.0, help="seconds of quiet engine output before the first prompt")
    ap.add_argument("--max-wait", type=float, default=240.0)
    ap.add_argument("--questions", type=int, default=len(WEB_QUESTIONS))
    ap.add_argument("--no-thinker-turns", action="store_true")
    a = ap.parse_args()

    scratch = Path(tempfile.mkdtemp(prefix="juno-web-"))
    (scratch / "vault").mkdir()
    (scratch / "support").mkdir()
    env = dict(os.environ, JUNO_SUPPORT_DIR=str(scratch / "support"), HF_HUB_OFFLINE="1", PYTHONUNBUFFERED="1")
    cmd = [a.python, "-u", "-s", str(Path(a.server) / "juno_server.py"), "--vault", str(scratch / "vault"),
           "--ui-dir", str(Path(a.resources) / "ui"), "--parent-pid", str(os.getpid()),
           "--llm", "mlx-community/gemma-4-e4b-it-4bit", "--voice", "breeze:female", "--text-prompt", "",
           "--name", "Juno", "--thinker", a.thinker]
    proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                            env=env, cwd=a.server)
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
        report = {"label": a.label, "thinker": a.thinker, "ready_s": round(time.monotonic() - t_start, 1)}
        report.update(asyncio.run(drive(port, lines, a, t_start)))
        web = report["web"]
        ok = [r for r in web if r["searched"] and r["sources_shown"]]
        fa = sorted(r["first_audio_s"] for r in web if r["first_audio_s"] is not None)
        tot = sorted(r["total_s"] for r in web)
        report["summary"] = {
            "searched": f"{sum(r['searched'] for r in web)}/{len(web)}",
            "sources_shown": f"{sum(r['sources_shown'] for r in web)}/{len(web)}",
            "sites_named_in_answer": f"{sum(r['cited'] for r in web)}/{len(web)}",
            "passed": f"{len(ok)}/{len(web)}",
            "median_first_audio_s": fa[len(fa) // 2] if fa else None,
            "max_first_audio_s": fa[-1] if fa else None,
            "median_total_s": tot[len(tot) // 2] if tot else None,
            "max_total_s": tot[-1] if tot else None,
        }
        print(json.dumps(report["summary"], indent=1))
        if a.out:
            Path(a.out).write_text(json.dumps(report, indent=1))
        log = scratch / "engine.log"
        log.write_text("\n".join(x for _, x in lines))
        print("engine log:", log)
    finally:
        proc.terminate()
        try:
            proc.wait(15)
        except subprocess.TimeoutExpired:
            proc.kill()


async def drive(port: int, lines: list, a, t_start: float) -> dict:
    import aiohttp
    async with aiohttp.ClientSession() as http:
        async with http.ws_connect(f"http://127.0.0.1:{port}/api/chat?voice=breeze:female", max_msg_size=0) as ws:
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
            pump_task = asyncio.create_task(pump())

            async def settle(limit: float) -> None:
                t_limit = time.monotonic() + limit
                while time.monotonic() < t_limit:
                    last = lines[-1][0] if lines else t_start
                    if time.monotonic() - last > a.settle:
                        return
                    await asyncio.sleep(0.5)

            async def ask(p: str) -> dict:
                n0 = len(lines)
                state["said"].clear()
                state["events"].clear()
                t0 = time.monotonic()
                await ws.send_str(json.dumps({"type": "say", "text": p}))
                await asyncio.sleep(0.5)
                while time.monotonic() - t0 < a.max_wait:
                    new = [x for _, x in lines[n0:]]
                    if any(x.startswith(("JUNO_LATENCY", "JUNO_WEB ")) for x in new) and state["s"] == "listening":
                        break
                    await asyncio.sleep(0.2)
                total = time.monotonic() - t0
                await asyncio.sleep(0.5)
                new = [x for _, x in lines[n0:]]
                said = " ".join(state["said"]).strip()
                srcs = [e for e in state["events"] if e.get("t") == "sources"]
                hosts = {re.sub(r"^www\.", "", re.sub(r"^https?://", "", i.get("url", "")).split("/")[0])
                         for e in srcs for i in e.get("items", [])}
                names = {h.split(".")[0] for h in hosts if h} - {""}
                lat = next((float(m.group(1)) for x in new if (m := re.search(r"end-of-speech to first audio ([\d.]+)s", x))), None)
                ans = next((float(m.group(1)) for x in new if (m := re.search(r"answer after tools at ([\d.]+)s", x))), None)
                if ans is None:
                    ans = next((float(m.group(1)) for x in new if x.startswith("JUNO_WEB ")
                                and (m := re.search(r"answer_start=([\d.]+)s", x))), None)
                r = {"prompt": p, "route": next((x.split(" ", 1)[1][:160] for x in new if x.startswith("JUNO_ROUTE")), "-"),
                     "searched": any(WEB_TOOL.match(x) for x in new),
                     "searches": [x[len("JUNO_TOOLCALL "):][:160] for x in new if WEB_TOOL.match(x)],
                     "sources_shown": bool(hosts), "cited": bool(names and any(n in said.lower() for n in names if len(n) > 2)),
                     "first_audio_s": lat, "answer_s": ans, "total_s": round(total, 1),
                     "headings": [e.get("text") for e in state["events"] if e.get("t") == "heading"],
                     "said": said[:700],
                     "engine": [x for x in new if x.startswith(("JUNO_WEB", "JUNO_ROUTE", "JUNO_TOOLCALL", "JUNO_LATENCY",
                                                               "JUNO_TIMING", "JUNO_TURN", "JUNO_STATUS Thinker",
                                                               "JUNO_ERROR"))]}
                flag = "PASS" if r["searched"] and r["sources_shown"] else "FAIL"
                print(f"{flag} first audio {lat if lat is not None else -1:5.2f}s  answer {ans if ans is not None else -1:5.2f}s  "
                      f"total {total:5.1f}s  cited={r['cited']}  {p[:60]}", flush=True)
                await asyncio.sleep(1.0)
                return r

            await settle(a.max_wait)
            out = {"web": [await ask(p) for p in WEB_QUESTIONS[: a.questions]]}
            if not a.no_thinker_turns:
                out["thinker"] = [await ask(THINKER_TURNS[0])]
                await settle(a.max_wait)          # a thinker woken in the background finishes loading first
                out["thinker"].append(await ask(THINKER_TURNS[1]))
                await settle(a.max_wait)
                out["after_wake"] = await ask(AFTER_WAKE)
            pump_task.cancel()
            return out


if __name__ == "__main__":
    main()
