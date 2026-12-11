"""v0.12.2: does the pipelined Breeze loop make the same audio as mlx_audio's stock loop, and how much faster is it?

    python breeze_pipeline_test.py --server <dir with voice_packs.py> [--voice male] [--rounds 2] [--with-lm REPO]

Loads Breeze on its own (a scratch support folder), then speaks the same sentences with the stock loop and the
pipelined one, alternating, with the same seed. Reports, per loop, the real-time factor (seconds of work per second
of speech) and the time to the first piece, and whether every sentence's audio is identical. --with-lm loads an
MLX language model too and decodes 24 tokens with it before every sentence, as a talker or thinker does between
sentences in a reply (shared GPU, memory traffic). GPU-heavy: run only in a test window.
"""
from __future__ import annotations

import argparse
import sys
import tempfile
import time
from pathlib import Path

import numpy as np

SENTENCES = [
    "Sure.",
    "A heat pump moves heat instead of making it, so it gives you about three units of heat for every unit of power.",
    "In winter it pulls warmth out of the outside air, even when it's cold, and pumps it inside.",
    "That's why it costs less to run than a plain electric heater, which turns one unit of power into one unit of heat.",
    "Want me to put the numbers on screen?",
]


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--server", required=True)
    ap.add_argument("--voice", default="male")
    ap.add_argument("--rounds", type=int, default=2)
    ap.add_argument("--with-lm", default="")
    a = ap.parse_args()
    sys.path.insert(0, a.server)
    import mlx.core as mx
    import voice_packs as vp

    packs = vp.PackVoices(Path(tempfile.mkdtemp(prefix="juno-breeze-")), emit=lambda *x: print(*x))
    voice = f"breeze:{a.voice}"
    packs.ensure(voice)
    lm = None
    if a.with_lm:
        from mlx_lm import load
        from mlx_lm.generate import generate_step
        lm, tok = load(a.with_lm)
        ids = mx.array(tok.encode("Tell me about heat pumps and how they work in winter."))

        def decode():
            for (_, _), n in zip(generate_step(ids, lm, max_tokens=24), range(24)):
                pass
    else:
        def decode():
            pass

    def run(pipe: bool, text: str):
        vp.BREEZE_PIPELINE = pipe
        decode()
        t0 = time.perf_counter()
        first, parts = None, []
        for x in packs.generate(voice, text):
            if first is None:
                first = time.perf_counter() - t0
            parts.append(x)
        took = time.perf_counter() - t0
        audio = np.concatenate(parts) if parts else np.zeros(0, np.float32)
        return took, first, audio

    run(True, "Warm up.")
    run(False, "Warm up.")
    stats = {False: [0.0, 0.0, []], True: [0.0, 0.0, []]}
    same, total = 0, 0
    for r in range(a.rounds):
        for text in SENTENCES:
            res = {}
            for pipe in ((False, True) if r % 2 == 0 else (True, False)):
                took, first, audio = run(pipe, text)
                res[pipe] = audio
                s = stats[pipe]
                s[0] += took
                s[1] += audio.size / vp.OUT_RATE
                s[2].append(first)
            total += 1
            eq = res[False].shape == res[True].shape and np.allclose(res[False], res[True], atol=1e-4)
            same += eq
            print(f"{len(text):3d}c stock {res[False].size / vp.OUT_RATE:5.2f}s audio, pipelined "
                  f"{res[True].size / vp.OUT_RATE:5.2f}s audio, identical={eq}", flush=True)
    for pipe, (took, sp, firsts) in stats.items():
        print(f"{'pipelined' if pipe else 'stock    '}: rtf {took / max(sp, 1e-6):.3f} ({took:.1f}s for {sp:.1f}s), "
              f"first piece median {sorted(firsts)[len(firsts) // 2]:.2f}s")
    print(f"identical audio: {same}/{total}")


if __name__ == "__main__":
    main()
