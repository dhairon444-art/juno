"""v0.10.3 speed: how long after you stop talking does Juno start, and does it keep talking without gaps?

    python latency_test.py --server <dir with juno_server.py> --resources <Juno.app/Contents/Resources> \
        --label before --out before.json [--thinker mlx-community/Qwen3.5-9B-4bit] [--no-thinker-turns]

Starts its own engine (Gemma 4 E4B talker, the thinker given, Breeze woman) with a scratch vault and a scratch support
folder (JUNO_SUPPORT_DIR), so the owner's notes, memory and prompt caches are never touched. It plays the part of the
app: the microphone is a real-time stream of 20 ms frames (a quiet noise floor between turns), and spoken turns are
macOS `say` speech (Samantha, 24 kHz) sent through it, so the turn detector, the end-of-speech wait and Parakeet all
run as they do live. App tools (reminders, calendar...) are answered by this script after 0.2 s, as EventKit would.

Measured on the client, from what really arrives on the WebSocket:
  first_audio:  the last speech sample sent -> the first Juno audio (the owner's "end of speech to first audio")
  answer:       for web, tool and thinker turns, the first audio after the "checking" / filler line
  max_gap:      the longest time the speaker would have had nothing to play once Juno started (a 3 s sentence that
                arrives 1 s after the previous one ran out is a 1 s gap); gaps>0.5: how many exceed the target
  total:        until Juno is listening again
plus the engine's own JUNO_TIMING (speech real-time factor, swap) for each turn.
Turns: chat (3 short spoken), long (2 spoken "explain" requests), tool (2 spoken reminder/calendar requests), web
(2 typed price questions), thinker (2 typed "think it through": the first wakes it, the second is warm).
GPU-heavy (~9 GB, ~14 GB with the thinker): run with Juno quit.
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
import wave
from pathlib import Path

import numpy as np

RATE = 24000
FRAME = 480

TURNS = [
    ("chat", "say", "Hey Juno, how's it going today?"),
    ("chat", "say", "What's a quick idea for dinner tonight?"),
    ("chat", "say", "Can you give me one tip to sleep better?"),
    ("long", "say", "Explain how a heat pump works, and why it's cheaper to run than a heater."),
    ("long", "say", "Tell me about the history of the Sydney Opera House."),
    ("tool", "say", "Remind me to call the bank tomorrow at ten in the morning."),
    ("tool", "say", "What's on my calendar tomorrow?"),
    ("web", "type", "How much does a MacBook Air M4 cost in Australia?"),
    ("web", "type", "What's the cheapest Optus or Telstra prepaid plan right now?"),
]
THINKER_TURNS = [
    ("thinker-wake", "type", "Think it through: should I take a cheap prepaid SIM or stay on a postpaid plan if I mostly use data?"),
    ("thinker-warm", "type", "Think it through: is it worth porting my number to a new provider, given that?"),
]
FAKE_TOOL = {
    "add_reminder": {"ok": True, "summary": "Reminder added: Call the bank (tomorrow 10:00)", "reminders": [
        {"id": "r1", "title": "Call the bank", "due": "tomorrow 10:00"}]},
    "calendar_events": {"ok": True, "summary": "2 events tomorrow", "events": [
        {"id": "e1", "title": "Dentist", "start": "tomorrow 09:30", "end": "10:00"},
        {"id": "e2", "title": "Team lunch", "start": "tomorrow 12:30", "end": "13:30"}]},
}


def speech_pcm(text: str, tmp: Path) -> np.ndarray:
    aiff = tmp / "u.aiff"
    wav = tmp / "u.wav"
    subprocess.run(["say", "-v", "Samantha", "-o", str(aiff), text], check=True)
    subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16@24000", "-c", "1", str(aiff), str(wav)], check=True)
    with wave.open(str(wav)) as w:
        x = np.frombuffer(w.readframes(w.getnframes()), "<i2").astype(np.float32) / 32768
    nz = np.flatnonzero(np.abs(x) > 0.01)
    return x[nz[0]: nz[-1] + 1] if nz.size else x


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--server", required=True)
    ap.add_argument("--resources", required=True)
    ap.add_argument("--python", default=str(Path.home() / "Library/Application Support/Juno/venv-smart/bin/python"))
    ap.add_argument("--thinker", default="mlx-community/Qwen3.5-9B-4bit")
    ap.add_argument("--talker", default="mlx-community/gemma-4-e4b-it-4bit")
    ap.add_argument("--voice", default="breeze:female")
    ap.add_argument("--no-thinker-turns", action="store_true")
    ap.add_argument("--only", default="", help="comma list of kinds to run (chat,long,tool,web)")
    ap.add_argument("--label", default="run")
    ap.add_argument("--out", default="")
    ap.add_argument("--max-wait", type=float, default=150.0)
    ap.add_argument("--extra", default="", help="extra engine arguments")
    ap.add_argument("--pause", type=float, default=-1.0,
                    help="v0.12.2: wait until the simulated speaker has played everything, plus this many seconds, "
                         "before the next turn (a listener who hears the reply out); default: 2 s after the reply is made")
    a = ap.parse_args()

    scratch = Path(tempfile.mkdtemp(prefix="juno-lat-"))
    (scratch / "vault").mkdir()
    (scratch / "support").mkdir()
    env = dict(os.environ, JUNO_SUPPORT_DIR=str(scratch / "support"), HF_HUB_OFFLINE="1", PYTHONUNBUFFERED="1")
    cmd = [a.python, "-u", "-s", str(Path(a.server) / "juno_server.py"), "--vault", str(scratch / "vault"),
           "--ui-dir", str(Path(a.resources) / "ui"), "--parent-pid", str(os.getpid()),
           "--llm", a.talker, "--voice", a.voice, "--text-prompt", "",
           "--name", "Juno"] + (["--thinker", a.thinker] if a.thinker else []) + a.extra.split()
    proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                            env=env, cwd=a.server)
    lines: list[tuple[float, str]] = []
    t_start = time.monotonic()

    def reader() -> None:
        for ln in proc.stdout:
            ln = ln.rstrip()
            lines.append((time.monotonic(), ln))
            if ln.startswith("JUNO_TOOL "):          # play the app: canned EventKit answers
                _, cid, body = ln.split(" ", 2)
                name = json.loads(body).get("name", "")
                res = FAKE_TOOL.get(name, {"ok": True, "summary": f"{name}: done"})

                def answer(cid=cid, res=res):
                    time.sleep(0.2)
                    proc.stdin.write(f"TOOL_RESULT {cid} {json.dumps(res)}\n")
                    proc.stdin.flush()
                threading.Thread(target=answer, daemon=True).start()
    threading.Thread(target=reader, daemon=True).start()

    turns = TURNS + ([] if a.no_thinker_turns or not a.thinker else THINKER_TURNS)
    if a.only:
        keep = set(a.only.split(","))
        turns = [t for t in turns if t[0].split("-")[0] in keep]
    pcm = {t[2]: speech_pcm(t[2], scratch) for t in turns if t[1] == "say"}
    try:
        port = None
        while port is None:
            if proc.poll() is not None:
                sys.exit("engine exited:\n" + "\n".join(x for _, x in lines[-30:]))
            port = next((int(ln.split()[1]) for _, ln in lines if ln.startswith("JUNO_READY ")), None)
            time.sleep(0.2)
        report = {"label": a.label, "ready_s": round(time.monotonic() - t_start, 1),
                  "turns": asyncio.run(drive(port, lines, turns, pcm, a))}
        report["summary"] = summarise(report["turns"])
        print(json.dumps(report["summary"], indent=1))
        if a.out:
            Path(a.out).write_text(json.dumps(report, indent=1))
        (scratch / "engine.log").write_text("\n".join(x for _, x in lines))
        print("engine log:", scratch / "engine.log")
    finally:
        proc.terminate()
        try:
            proc.wait(15)
        except subprocess.TimeoutExpired:
            proc.kill()


def med(xs):
    xs = sorted(x for x in xs if x is not None)
    return round(xs[len(xs) // 2], 2) if xs else None


def summarise(rows: list[dict]) -> dict:
    out = {}
    for kind in ("chat", "long", "tool", "web", "thinker-wake", "thinker-warm"):
        r = [x for x in rows if x["kind"] == kind]
        if r:
            out[kind] = {"first_audio_med": med(x["first_audio_s"] for x in r),
                         "first_audio_max": max((x["first_audio_s"] or 0) for x in r),
                         "answer_med": med(x["answer_s"] for x in r),
                         "max_gap": max(x["max_gap_s"] for x in r),
                         "gaps_over_0.5": sum(x["gaps_over_half"] for x in r),
                         "rtf_med": med(x["rtf"] for x in r),
                         "total_med": med(x["total_s"] for x in r)}
    return out


async def drive(port: int, lines: list, turns: list, pcm: dict, a) -> list[dict]:
    import aiohttp
    rng = np.random.default_rng(1)
    async with aiohttp.ClientSession() as http:
        async with http.ws_connect(f"http://127.0.0.1:{port}/api/chat?voice={a.voice}", max_msg_size=0) as ws:
            st = {"s": "", "audio": [], "events": [], "said": []}
            mic: list[np.ndarray] = []          # speech waiting to go out; noise otherwise

            async def pump() -> None:
                async for m in ws:
                    if m.type != aiohttp.WSMsgType.BINARY or not m.data:
                        continue
                    k, body = m.data[0], m.data[1:]
                    if k == 1:
                        st["audio"].append((time.monotonic(), len(body) / 2 / RATE))
                    elif k == 7:
                        st["s"] = body.decode()
                    elif k == 2:
                        st["said"].append(body.decode(errors="replace"))
                    elif k == 9:
                        try:
                            st["events"].append(json.loads(body.decode()))
                        except ValueError:
                            pass

            async def mic_loop() -> None:
                t_next = time.monotonic()
                while True:
                    if mic:
                        x = mic[0][:FRAME]
                        mic[0] = mic[0][FRAME:]
                        if mic[0].size == 0:
                            mic.pop(0)
                            st["speech_end"] = time.monotonic() + x.size / RATE
                        x = np.pad(x, (0, FRAME - x.size))
                    else:
                        x = np.zeros(FRAME, np.float32)
                    x = x + rng.standard_normal(FRAME).astype(np.float32) * 3e-4
                    await ws.send_bytes(b"\x01" + (np.clip(x, -1, 1) * 32767).astype("<i2").tobytes())
                    t_next += FRAME / RATE
                    await asyncio.sleep(max(0.0, t_next - time.monotonic()))

            tasks = [asyncio.create_task(pump()), asyncio.create_task(mic_loop())]
            await asyncio.sleep(8.0)
            rows = []
            for kind, how, text in turns:
                if kind.startswith("thinker") and any("waking the thinker" in x for _, x in lines):
                    # a thinker woken in the background by an earlier turn: let it finish (both runs alike)
                    t_w = time.monotonic()
                    while time.monotonic() - t_w < 120 and not any("Thinker woke in the background" in x for _, x in lines):
                        await asyncio.sleep(0.5)
                    await asyncio.sleep(3.0)
                n0 = len(lines)
                st["audio"].clear()
                st["events"].clear()
                st["said"].clear()
                st.pop("speech_end", None)
                if how == "say":
                    mic.append(pcm[text].copy())
                    while "speech_end" not in st:
                        await asyncio.sleep(0.02)
                    t_end = st["speech_end"]
                else:
                    t_end = time.monotonic()
                    await ws.send_str(json.dumps({"type": "say", "text": text}))
                await asyncio.sleep(1.0)
                while time.monotonic() - t_end < a.max_wait:
                    new = [x for _, x in lines[n0:]]
                    if any(x.startswith("JUNO_TIMING") for x in new) and st["s"] == "listening":
                        break
                    await asyncio.sleep(0.2)
                total = time.monotonic() - t_end
                await asyncio.sleep(0.3)
                new = [x for _, x in lines[n0:]]
                aud = list(st["audio"])
                first = (aud[0][0] - t_end) if aud else None
                # playback simulation: the speaker plays pieces back to back as they arrive
                clock, gaps = None, []
                for t, d in aud:
                    if clock is not None and t > clock:
                        gaps.append((t, t - clock))
                    clock = max(clock or t, t) + d
                # the answer proper: first audio after a pause in the stream once the ack/filler ran dry
                lat = next((x for x in new if x.startswith("JUNO_LATENCY")), "")
                m = re.search(r"answer after tools at ([\d.]+)s", lat)
                answer = float(m.group(1)) if m else None
                # the wait between a "checking"/filler line and the answer itself is not a gap between sentences
                hold = [g for t, g in gaps if answer is not None and t <= t_end + answer + 1.5]
                gaps = [g for t, g in gaps if not (answer is not None and t <= t_end + answer + 1.5)]
                tm = next((x for x in new if x.startswith("JUNO_TIMING")), "")
                rtf = re.search(r"speech_rtf=([\d.]+)", tm)
                swap = re.search(r"swap_used=([\d.]+)", tm)
                row = {"kind": kind, "text": text, "first_audio_s": round(first, 2) if first is not None else None,
                       "answer_s": answer, "max_gap_s": round(max(gaps, default=0.0), 2),
                       "gaps_over_half": sum(g > 0.5 for g in gaps), "gap_total_s": round(sum(gaps), 2),
                       "hold_s": round(sum(hold), 2), "audio_in": [(round(t - t_end, 2), round(d, 2)) for t, d in aud],
                       "audio_s": round(sum(d for _, d in aud), 1), "rtf": float(rtf.group(1)) if rtf else None,
                       "swap_gb": float(swap.group(1)) if swap else None, "total_s": round(total, 1),
                       "said": " ".join(st["said"]).strip()[:400],
                       "engine": [x for x in new if x.startswith(("JUNO_LATENCY", "JUNO_TIMING", "JUNO_ROUTE",
                                                                 "JUNO_TOOLCALL", "JUNO_WEB", "JUNO_ERROR", "JUNO_SPEECH",
                                                                 "JUNO_TURN"))]}
                rows.append(row)
                print(f"{kind:13s} first {row['first_audio_s']}s answer {answer}s max_gap {row['max_gap_s']}s "
                      f"(>0.5: {row['gaps_over_half']}) audio {row['audio_s']}s rtf {row['rtf']} total {row['total_s']}s "
                      f"| {row['said'][:90]}", flush=True)
                if a.pause >= 0 and clock is not None:
                    await asyncio.sleep(max(0.0, clock - time.monotonic()) + a.pause)
                else:
                    await asyncio.sleep(2.0)
            for t in tasks:
                t.cancel()
            return rows


if __name__ == "__main__":
    main()
