"""End-to-end check of the v0.12 topic map on a scratch engine (text-only Chat mode, its own port, vault and
support folder; the running Juno is never touched). Sends typed turns and reports, per turn, the reply time,
how long after the reply the map arrived, and the engine's TOPICS line. Then ends the talk and checks the
session note has the map. Usage: python tools/topic_e2e_test.py <scratch dir> [talker]"""
import asyncio
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent.parent
TURNS = ["Is an e-bike worth it for my 9 km commute? I spend about $45 a week on the train.",
         "There's a big hill on my route. Hub motor or mid-drive? Say a hub bike is $1,900 and a mid-drive $3,200.",
         "What about theft? I'd lock it outside the library.",
         "Okay, I'll test ride both this Saturday.",
         "Different thing: what should I cook tonight with chickpeas and spinach?"]   # v0.13: a new subject goes under root


async def main() -> int:
    import aiohttp
    scratch = Path(sys.argv[1]); scratch.mkdir(parents=True, exist_ok=True)
    talker = sys.argv[2] if len(sys.argv) > 2 else "mlx-community/Qwen3-4B-Instruct-2507-4bit"
    vault, support = scratch / "vault", scratch / "support"
    vault.mkdir(exist_ok=True); support.mkdir(exist_ok=True)
    port = 18765
    env = dict(os.environ, JUNO_SUPPORT_DIR=str(support), HF_HUB_OFFLINE="1")
    log = open(scratch / "engine.log", "w")
    proc = subprocess.Popen([sys.executable, "-u", str(HERE / "server" / "juno_server.py"), "--vault", str(vault),
                             "--ui-dir", str(HERE / "Resources" / "ui"), "--port", str(port), "--llm", talker, "--chat"],
                            stdin=subprocess.PIPE, stdout=log, stderr=subprocess.STDOUT, env=env)   # stdin open: the engine quits when it closes
    try:
        async with aiohttp.ClientSession() as http:
            for _ in range(240):
                await asyncio.sleep(1)
                try:
                    async with http.get(f"http://127.0.0.1:{port}/api/status") as r:
                        st = await r.json(content_type=None)
                        if st.get("ready") or st.get("state") == "ready":
                            break
                except Exception:
                    pass
                if proc.poll() is not None:
                    print("engine exited"); return 1
            async with http.ws_connect(f"http://127.0.0.1:{port}/api/chat?topics=1") as ws:
                state = {"s": ""}
                maps: list = []

                async def reader():
                    async for m in ws:
                        if m.type != aiohttp.WSMsgType.BINARY or not m.data:
                            continue
                        k, body = m.data[0], m.data[1:]
                        if k == 7:
                            state["s"] = body.decode()
                            state["t"] = time.monotonic()
                        elif k == 9:
                            e = json.loads(body)
                            if e.get("t") == "topicmap":
                                maps.append((time.monotonic(), e))
                rd = asyncio.create_task(reader())
                await asyncio.sleep(2)
                for text in TURNS:
                    n0 = len(maps)
                    t0 = time.monotonic()
                    await ws.send_str(json.dumps({"type": "say", "text": text}))
                    while state["s"] != "thinking" and time.monotonic() - t0 < 10:
                        await asyncio.sleep(0.05)
                    while state["s"] != "listening" and time.monotonic() - t0 < 120:
                        await asyncio.sleep(0.05)
                    t_reply = state.get("t", time.monotonic())
                    while len(maps) <= n0 and time.monotonic() - t_reply < 40:
                        await asyncio.sleep(0.05)
                    if len(maps) > n0:
                        t_map, e = maps[-1]
                        det = sum(len(r_.get("details") or []) for r_ in e["outline"])
                        print(f"{text!r}: reply {t_reply - t0:.1f}s, map {t_map - t_reply:.2f}s after the reply, "
                              f"{len(e['outline'])} topics, {det} details, style {e['style']}")
                    else:
                        print(f"{text!r}: reply {t_reply - t0:.1f}s, NO MAP")
                await ws.send_str(json.dumps({"type": "topic_style", "style": "explore"}))
                await asyncio.sleep(1)
                print("pinned:", maps[-1][1].get("pinned"), maps[-1][1].get("reason"))
                if len(sys.argv) > 3:   # the last map event, for screenshots (-JunoDemoTopics)
                    Path(sys.argv[3]).write_text(json.dumps(maps[-1][1]))
                await ws.close()
                rd.cancel()
            await asyncio.sleep(4)
    finally:
        proc.terminate()
        try:
            proc.wait(10)
        except subprocess.TimeoutExpired:
            proc.kill()
        log.close()
    lines = (scratch / "engine.log").read_text().splitlines()
    for l in lines:
        if "TOPICS" in l or "LATENCY" in l or "ERROR" in l or "Traceback" in l:
            print(l[:400])
    notes = sorted((vault / "Sessions").rglob("*.md"))
    if notes:
        txt = notes[-1].read_text()
        print("note:", notes[-1].name, "has map:", "## Conversation map" in txt, "details:", "**Details:**" in txt, "style line:",
              (re.search(r"^Style: .*$", txt, re.M) or [""])[0])
    return 0


if __name__ == "__main__":
    raise SystemExit(asyncio.run(main()))
