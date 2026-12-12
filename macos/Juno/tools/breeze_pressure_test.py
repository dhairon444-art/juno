"""v0.19 investigation: why does Breeze slow down (RTF ~1.0 one run, ~1.8 the next) on the 24 GB M4?

    python breeze_pressure_test.py --server <dir with voice_packs.py> [--hog-gb 6] [--idle 25]

Loads Breeze on its own (scratch support folder, the owner's male voice) and measures its real-time factor (seconds of
work per second of speech) in phases, each separating one suspect:
  base     warm, nothing else running from this test
  cpu      every CPU core kept busy by `yes` (the Python frame loop needs the CPU between GPU steps)
  hot      ~3 minutes of back-to-back speech (heat on a fanless Mac), RTF per round
  pressure another process holds and keeps touching --hog-gb of memory while Breeze sits idle for --idle seconds,
           then Breeze speaks again (are its weights paged out between turns?), without and then with MLX wiring
Each line also has the swap in use, the 1-minute load average and the thermal state (pmset -g therm).
GPU and memory heavy for a few minutes: run only in an agreed test window.
"""
from __future__ import annotations

import argparse
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

SENTENCES = [
    "A heat pump moves heat instead of making it, so it gives you about three units of heat for every unit of power.",
    "In winter it pulls warmth out of the outside air, even when it's cold, and pumps it inside.",
    "That's why it costs less to run than a plain electric heater.",
    "Want me to put the numbers on screen?",
]

HOG = r"""
import sys, time, numpy as np
gb = float(sys.argv[1]); n = int(gb * 1e9 / 8)
a = np.ones(n, dtype=np.float64)          # touched: really resident
print("ready", flush=True)
end = time.time() + float(sys.argv[2])
while time.time() < end:                   # keep it hot, so the OS evicts other memory rather than this
    a[::512] += 1.0
    time.sleep(0.05)
"""


def sh(cmd: list[str]) -> str:
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=5).stdout
    except Exception:
        return ""


def vmstat(key: str) -> int:
    for ln in sh(["vm_stat"]).splitlines():
        if ln.startswith(key + ":"):
            return int(ln.split()[-1].rstrip("."))
    return 0


def pageins() -> int:
    return vmstat("Pageins")


def sysinfo() -> str:
    swap = sh(["sysctl", "-n", "vm.swapusage"]).split("used = ")[-1].split("M")[0].strip()
    therm = sh(["pmset", "-g", "therm"])
    lim = next((ln.split("=")[-1].strip() for ln in therm.splitlines() if "Speed_Limit" in ln), "-")
    warn = "warning" if "warning level" in therm.lower() and "no thermal warning" not in therm.lower() else "ok"
    return f"swap {float(swap or 0) / 1024:.1f}GB load {os.getloadavg()[0]:.1f} therm {warn}/{lim}"


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--server", required=True)
    ap.add_argument("--hog-gb", type=float, default=6.0)
    ap.add_argument("--idle", type=float, default=25.0)
    ap.add_argument("--hot-rounds", type=int, default=8)
    ap.add_argument("--only", default="base,cpu,hot,pressure")
    ap.add_argument("--cool", type=float, default=0.0, help="idle this long first (cool down)")
    ap.add_argument("--order", default="off,on", help="pressure phases: wiring off/on, in this order")
    ap.add_argument("--prewarm", action="store_true", help="speak a short throwaway phrase (discarded) right before the "
                    "measured sentence, as Juno could while the owner is still talking")
    a = ap.parse_args()
    sys.path.insert(0, a.server)
    import mlx.core as mx
    import voice_packs as vp

    packs = vp.PackVoices(Path(tempfile.mkdtemp(prefix="juno-breeze-")), emit=lambda *x: None)
    voice = "breeze:male"
    packs.ensure(voice)
    print(f"Breeze loaded: active {mx.get_active_memory() / 1e9:.2f} GB | {sysinfo()}", flush=True)

    def say(text: str) -> tuple[float, float, float]:
        t0 = time.perf_counter()
        first, n = None, 0
        for x in packs.generate(voice, text):
            if first is None:
                first = time.perf_counter() - t0
            n += x.size
        return time.perf_counter() - t0, n / vp.OUT_RATE, first or 0.0

    def round_(label: str, sentences=SENTENCES) -> float:
        took = sp = 0.0
        firsts = []
        for s in sentences:
            t, d, f = say(s)
            took, sp = took + t, sp + d
            firsts.append(f)
        r = took / max(sp, 1e-6)
        print(f"{label:28s} rtf {r:.2f} ({took:.1f}s for {sp:.1f}s) first piece {min(firsts):.2f}-{max(firsts):.2f}s | "
              f"{sysinfo()}", flush=True)
        return r

    only = set(a.only.split(","))
    if a.cool:
        print(f"cooling down {a.cool:.0f}s", flush=True)
        time.sleep(a.cool)
    say("Warm up.")
    if "base" in only:
        round_("base")
        round_("base again")
    if "cpu" in only:
        hogs = [subprocess.Popen(["yes"], stdout=subprocess.DEVNULL) for _ in range(os.cpu_count() or 8)]
        try:
            time.sleep(1)
            round_(f"cpu: {len(hogs)} busy cores")
        finally:
            for h in hogs:
                h.kill()
        time.sleep(2)
        round_("base after cpu")
    if "hot" in only:
        for i in range(a.hot_rounds):
            round_(f"hot round {i + 1}")
    if "pressure" in only:
        for wired in [x == "on" for x in a.order.split(",")]:
            if wired:
                gb = mx.get_active_memory() / 1e9 + 0.5
                mx.set_wired_limit(int(gb * 1e9))
                tag = f"wired {gb:.1f}GB"
            else:
                mx.set_wired_limit(0)
                tag = "not wired"
            round_(f"{tag}: before", SENTENCES[:2])
            hog = subprocess.Popen([sys.executable, "-c", HOG, str(a.hog_gb), str(a.idle + 120)],
                                   stdout=subprocess.PIPE, text=True)
            try:
                hog.stdout.readline()
                time.sleep(a.idle)      # Breeze idle while the other process keeps its memory hot
                if a.prewarm:
                    tw = time.perf_counter()
                    say("Okay.")
                    print(f"   prewarm (discarded): {time.perf_counter() - tw:.2f}s", flush=True)
                p0, d0 = pageins(), vmstat("Decompressions")
                t, d, f = say(SENTENCES[3])
                print(f"   during that sentence: {pageins() - p0} pages read from disk, "
                      f"{vmstat('Decompressions') - d0} pages decompressed", flush=True)
                print(f"{tag}: first sentence after {a.idle:.0f}s idle with a {a.hog_gb:.0f} GB hog: "
                      f"{t:.2f}s for {d:.1f}s audio (rtf {t / max(d, 1e-6):.2f}), first piece {f:.2f}s | {sysinfo()}",
                      flush=True)
                round_(f"{tag}: with hog, warm again", SENTENCES[:2])
            finally:
                hog.kill()
            time.sleep(3)


if __name__ == "__main__":
    main()
