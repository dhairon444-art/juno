"""The Model panel's pin (v0.15), against a running engine: does a pick apply from the next turn, and only then?

    python route_pin_test.py --live PORT     # a running engine with a talker and a thinker

Over the engine's WebSocket (the same {"type":"route"} message the Model panel sends) it checks:
  1. pin talker: confirmed by a "route" event; the next turn's "brain" event says talker.
  2. pin thinker: confirmed; the next turn is answered by the thinker (or, if it was asleep, the talker answers
     that one turn while it wakes, as in Auto; reported, not failed).
  3. a pick made DURING a reply: the reply keeps its brain (no second "brain" event in that turn) and the
     following turn uses the new pin.
  4. back to Auto: confirmed.
Exit code 1 when a check fails. GPU-heavy (loads the talker and the thinker): run only when nobody is using Juno.
"""
from __future__ import annotations

import argparse
import asyncio
import json
import sys
import time


async def run(port: int) -> int:
    import aiohttp
    fails: list[str] = []
    q = {"voice": "breeze:female", "persona": "", "web": "0", "think": "0", "orch": "auto"}
    async with aiohttp.ClientSession() as s:
        async with s.ws_connect(f"http://127.0.0.1:{port}/api/chat", params=q, max_msg_size=0) as ws:
            first = await ws.receive(timeout=120)
            if first.type != aiohttp.WSMsgType.BINARY or first.data[:1] != b"\x00":
                print("engine didn't start a conversation")
                return 1

            async def events(until, timeout=120.0):
                """Collect events until until(e) is true or the reply has been quiet for a while."""
                got, t0, last_audio = [], time.time(), None
                while time.time() - t0 < timeout:
                    try:
                        m = await ws.receive(timeout=1.0)
                    except asyncio.TimeoutError:
                        if last_audio and time.time() - last_audio > 4:
                            break
                        continue
                    if m.type != aiohttp.WSMsgType.BINARY:
                        if m.type in (aiohttp.WSMsgType.CLOSE, aiohttp.WSMsgType.CLOSED, aiohttp.WSMsgType.ERROR):
                            break
                        continue
                    if m.data[:1] == b"\x01":
                        last_audio = time.time()
                    elif m.data[:1] == b"\x09":
                        e = json.loads(m.data[1:])
                        got.append(e)
                        if until(e):
                            break
                return got

            async def pin(route: str) -> None:
                await ws.send_str(json.dumps({"type": "route", "route": route}))
                ev = await events(lambda e: e.get("t") == "route", timeout=10)
                ok = any(e.get("t") == "route" and e.get("route") == route for e in ev)
                print(f"  pin {route}: {'confirmed' if ok else 'NOT confirmed'}")
                if not ok:
                    fails.append(f"pin {route} not confirmed")

            async def turn(text: str, mid_pin: str | None = None) -> list[str]:
                await ws.send_str(json.dumps({"type": "say", "text": text}))
                brains: list[str] = []
                if mid_pin:
                    ev = await events(lambda e: e.get("t") == "brain")
                    brains += [e.get("who") for e in ev if e.get("t") == "brain"]
                    await ws.send_str(json.dumps({"type": "route", "route": mid_pin}))
                ev = await events(lambda e: False)
                brains += [e.get("who") for e in ev if e.get("t") == "brain"]
                return brains

            await pin("talker")
            b = await turn("In one short sentence: what is the capital of France?")
            print(f"  turn after pin talker: {b}")
            if b[:1] != ["talker"]:
                fails.append(f"pinned talker but the turn went to {b}")

            await pin("thinker")
            b = await turn("In two sentences, why do we have seasons?")
            print(f"  turn after pin thinker: {b}")
            if b[:1] != ["thinker"]:
                print("    (the thinker may have been asleep: the talker answers one turn while it wakes)")
                b = await turn("In two sentences, why is the sea salty?")
                print(f"  next turn: {b}")
                if b[:1] != ["thinker"]:
                    fails.append(f"pinned thinker but turns went to {b}")

            await pin("talker")
            b = await turn("In three sentences, describe how rain forms.", mid_pin="thinker")
            print(f"  turn with a pick made mid-reply: {b}")
            if b != ["talker"]:
                fails.append(f"the reply in progress changed brain: {b}")
            b = await turn("In one sentence, what is photosynthesis?")
            print(f"  the turn after: {b}")
            if b[:1] != ["thinker"]:
                fails.append(f"the mid-reply pick didn't apply to the next turn: {b}")

            await pin("auto")
            await ws.close()
    print("FAIL: " + "; ".join(fails) if fails else "PASS")
    return 1 if fails else 0


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("--live", type=int, required=True, help="port of a running engine")
    return asyncio.run(run(p.parse_args().live))


if __name__ == "__main__":
    sys.exit(main())
