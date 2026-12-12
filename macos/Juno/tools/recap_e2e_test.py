"""End-to-end check of the v0.13 Recap on a scratch engine (text-only Chat mode, its own port, vault and support
folder; the running Juno is never touched). Sends typed turns about an e-bike, ends the talk, then waits for the
after-talk work and reports how long the summary call and the recap call took (from the engine's MEMORY lines),
and checks the session note has a Recap with linked key moments. Usage: python tools/recap_e2e_test.py <scratch dir> [talker]"""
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
         "There's a big hill near Royal Parade. Hub motor or mid-drive?",
         "Compare a hub bike around $1,900 with a mid-drive around $3,200.",
         "What about theft? I'd lock it outside the library.",
         "And rainy days?",
         "Okay, I'll test ride both this Saturday and check the bike cage first."]


async def main() -> int:
    import aiohttp
    scratch = Path(sys.argv[1]); scratch.mkdir(parents=True, exist_ok=True)
    talker = sys.argv[2] if len(sys.argv) > 2 else "mlx-community/Qwen3-4B-Instruct-2507-4bit"
    vault, support = scratch / "vault", scratch / "support"
    vault.mkdir(exist_ok=True); support.mkdir(exist_ok=True)
    port = 18767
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
                        print(f"{text!r}: reply {t_reply - t0:.1f}s, map {t_map - t_reply:.2f}s after the reply, "
                              f"{len(e['outline'])} topics, style {e['style']}")
                    else:
                        print(f"{text!r}: reply {t_reply - t0:.1f}s, NO MAP")
                await ws.close()
                rd.cancel()
            t_end = time.monotonic()
            done = None
            for _ in range(600):   # the after-talk work: summary call, then the recap call
                await asyncio.sleep(0.5)
                txt = (scratch / "engine.log").read_text(errors="replace")
                done = re.search(r"recap (written|skipped|failed|deferred)[^\n]*", txt)
                if done:
                    break
            print(f"after-talk work finished {time.monotonic() - t_end:.1f}s after the talk ended:",
                  done.group(0) if done else "TIMED OUT")
    finally:
        proc.terminate()
        try:
            proc.wait(10)
        except subprocess.TimeoutExpired:
            proc.kill()
        log.close()
    lines = (scratch / "engine.log").read_text().splitlines()
    for l in lines:
        if "MEMORY" in l or "re-primed" in l or "LATENCY" in l or "ERROR" in l or "Traceback" in l:
            print(l[:400])
    notes = sorted((vault / "Sessions").rglob("*.md"))
    if notes:
        txt = notes[-1].read_text()
        rc = re.search(r"%% recap start %%\n(.*?)%% recap end %%", txt, re.S)
        print("note:", notes[-1], "| map:", "## Conversation map" in txt, "| recap:", bool(rc),
              "| block ids:", len(re.findall(r"^\^t\d+", txt, re.M)))
        if rc:
            print(rc.group(1))
    return 0


if __name__ == "__main__":
    raise SystemExit(asyncio.run(main()))
