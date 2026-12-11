"""Juno's four voices, switched one after another: which engine and speaker really made the audio? (v0.10.1)

    python voice_switch_test.py                      # in-process: the app's voice packs, one at a time
    python voice_switch_test.py --write-previews DIR # also save the short preview clips the app ships
    python voice_switch_test.py --live PORT          # a running engine: switch mid-conversation over its
                                                     #  WebSocket, the same message Settings > Voice sends

For each voice in turn (Breeze woman, Breeze man, Ming Emma, Ming James, then back to Breeze woman) it
speaks one sentence and checks:
  - the engine and speaker that made it (voice_packs.PackVoices.last; live: the engine's "spoke" event),
  - only one voice model is loaded (in-process),
  - the audio's median pitch fits the speaker (a woman above 165 Hz, a man below 150 Hz).
Exit code 1 when any check fails. GPU-heavy (one voice model, ~2-3.5 GB; live also needs the engine):
run with Juno quit, or with --live against the installed app when nobody is talking to it.
"""
from __future__ import annotations

import argparse
import asyncio
import json
import sys
import time
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "server"))
sys.path.insert(0, str(HERE))

from voice_metrics import median_f0, write_wav  # noqa: E402

RATE = 24000
ORDER = [
    ("breeze:female", "breeze", "female", "woman"),
    ("breeze:male", "breeze", "male", "man"),
    ("ming:US_Emma", "ming", "US_Emma", "woman"),
    ("ming:US_James", "ming", "US_James", "man"),
    ("breeze:female", "breeze", "female", "woman"),
]
SENTENCE = "Sure, I can help with that. Here is what I found for you today."
PREVIEW_TEXT = "Hi, I'm Juno. This is how I sound."   # the same as juno_server.PREVIEW_TEXT


def gender_ok(f0: float, gender: str) -> bool:
    return f0 > 165 if gender == "woman" else 0 < f0 < 150


def report(rows: list[dict]) -> int:
    ok = True
    print(f"{'asked for':15} {'spoke':15} {'engine':10} {'f0 Hz':>6}  {'sec':>4}  result")
    for r in rows:
        good = r["spoke"] == r["want"] and r["pack_ok"] and gender_ok(r["f0"], r["gender"]) and r["one_model"]
        ok &= good
        print(f"{r['want']:15} {r['spoke']:15} {r['engine']:10} {r['f0']:6.0f}  {r['sec']:4.1f}  "
              f"{'PASS' if good else 'FAIL'}{'' if r['one_model'] else ' (more than one voice model loaded)'}")
    print("PASS" if ok else "FAIL")
    return 0 if ok else 1


def run_local(a) -> int:
    import mlx.core as mx
    from voice_packs import PackVoices

    from juno_common import support_dir
    packs = PackVoices(support_dir(), emit=lambda k, m: print(f"  [{k}] {m}"))
    rows = []
    for want, pack, speaker, gender in ORDER:
        t = time.time()
        pcm = np.concatenate(list(packs.generate(want, SENTENCE)))
        last = dict(packs.last)
        f0 = median_f0(pcm, RATE)
        rows.append(dict(want=want, spoke=last.get("voice", "?"), engine=last.get("engine", "?"),
                         pack_ok=last.get("pack") == pack and last.get("speaker") == speaker,
                         one_model=list(packs.models) == [pack], f0=f0, gender=gender, sec=time.time() - t))
        if a.wav_dir:
            write_wav(Path(a.wav_dir) / f"switch-{len(rows)}-{want.replace(':', '-')}.wav", pcm)
    if a.write_previews:
        out = Path(a.write_previews)
        out.mkdir(parents=True, exist_ok=True)
        for want, *_ in ORDER[:4]:
            pcm = np.concatenate(list(packs.generate(want, PREVIEW_TEXT)))
            write_wav(out / f"preview-{want.replace(':', '-')}.wav", pcm)
            print(f"  preview {want}: {pcm.shape[0] / RATE:.1f} s")
    packs.unload()
    mx.clear_cache()
    return report(rows)


async def run_live(a) -> int:
    import aiohttp
    rows = []
    q = {"voice": ORDER[0][0], "persona": "", "web": "0", "think": "0", "orch": "off"}
    async with aiohttp.ClientSession() as s:
        async with s.ws_connect(f"http://127.0.0.1:{a.live}/api/chat", params=q, max_msg_size=0) as ws:
            first = await ws.receive(timeout=60)
            if first.type != aiohttp.WSMsgType.BINARY or first.data[:1] != b"\x00":
                print("engine didn't start a conversation:", first.data[:200] if first.data else first.type)
                return 1
            note = None
            for want, pack, speaker, gender in ORDER:
                await ws.send_str(json.dumps({"type": "voice", "voice": want}))
                t = time.time()
                switched = None
                # The switch is confirmed by a "voice" event (loading a model takes a few seconds).
                while switched is None and time.time() - t < 40:
                    m = await ws.receive(timeout=40)
                    if m.type == aiohttp.WSMsgType.BINARY and m.data[:1] == b"\x09":
                        e = json.loads(m.data[1:])
                        note = e.get("path") if e.get("t") == "note" else note
                        if e.get("t") == "voice" and e.get("requested") == want:
                            switched = e
                switch_s = time.time() - t
                await ws.send_str(json.dumps({"type": "say", "text": f"Please say exactly this and nothing else: {SENTENCE}"}))
                audio, spoke, quiet_since = [], [], None
                t1 = time.time()
                while time.time() - t1 < 90:
                    try:
                        m = await ws.receive(timeout=1.0)
                    except asyncio.TimeoutError:
                        if audio and quiet_since and time.time() - quiet_since > 4:
                            break
                        continue
                    if m.type != aiohttp.WSMsgType.BINARY:
                        if m.type in (aiohttp.WSMsgType.CLOSE, aiohttp.WSMsgType.CLOSED, aiohttp.WSMsgType.ERROR):
                            break
                        continue
                    kind = m.data[:1]
                    if kind == b"\x01":
                        audio.append(np.frombuffer(m.data[1:], "<i2").astype(np.float32) / 32768)
                        quiet_since = time.time()
                    elif kind == b"\x09":
                        e = json.loads(m.data[1:])
                        if e.get("t") == "spoke":
                            spoke.append(e)
                pcm = np.concatenate(audio) if audio else np.zeros(1, np.float32)
                said = {e.get("voice") for e in spoke}
                last = spoke[-1] if spoke else {}
                rows.append(dict(want=want, spoke=",".join(sorted(said)) or "-", engine=last.get("engine", "?"),
                                 pack_ok=said == {want} and last.get("pack") == pack and last.get("speaker") == speaker,
                                 one_model=True, f0=median_f0(pcm, RATE), gender=gender, sec=switch_s))
                print(f"  {want}: switch confirmed in {switch_s:.1f}s, {pcm.shape[0] / RATE:.1f}s of audio")
                if a.wav_dir:
                    write_wav(Path(a.wav_dir) / f"live-{len(rows)}-{want.replace(':', '-')}.wav", pcm)
            await ws.close()
    print(f"session note written by this test: {note}")
    print("(sec = time from the switch message to the engine confirming it)")
    return report(rows)


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("--live", type=int, default=0, help="port of a running engine")
    p.add_argument("--wav-dir", default="")
    p.add_argument("--write-previews", default="")
    a = p.parse_args()
    if a.wav_dir:
        Path(a.wav_dir).mkdir(parents=True, exist_ok=True)
    return asyncio.run(run_live(a)) if a.live else run_local(a)


if __name__ == "__main__":
    sys.exit(main())
