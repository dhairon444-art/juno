"""Offline check for server/talker_cache.py on the CPU: a tiny random Gemma-4-style model with a sliding window of 8.

Reading prompt A, then a stale tail, then trimming back to the end of A (snapshot) and reading B must give the same
next-token logits as reading A + B from scratch. Also: the old path (mlx_lm trim_prompt_cache) trims nothing here.

    python tools/test_talker_cache.py
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "server"))
import mlx.core as mx  # noqa: E402

mx.set_default_device(mx.cpu)
from mlx_lm.models.cache import make_prompt_cache, trim_prompt_cache  # noqa: E402
from mlx_lm.models.gemma4_text import Model, ModelArgs  # noqa: E402

import talker_cache as tc  # noqa: E402

mx.random.seed(0)
args = ModelArgs(hidden_size=64, num_hidden_layers=6, intermediate_size=128, num_attention_heads=2, head_dim=16,
                 global_head_dim=32, num_key_value_heads=1, num_kv_shared_layers=2, vocab_size=300,
                 vocab_size_per_layer_input=300, hidden_size_per_layer_input=8, sliding_window=8,
                 sliding_window_pattern=3)
model = Model(args)
mx.eval(model.parameters())
fails = 0


def check(cond, what):
    global fails
    print(("ok   " if cond else "FAIL ") + what)
    fails += not cond


def read(cache, toks):
    out = model(mx.array([toks]), cache=cache)
    mx.eval(out)
    return out[0, -1]


A = list(range(10, 40))      # 30 tokens: more than the window
STALE = list(range(200, 212))
B = list(range(50, 58))

ref = read(make_prompt_cache(model), A + B)

cache = make_prompt_cache(model)
check(any(type(c).__name__ == "RotatingKVCache" for c in cache), "the model has sliding-window layers")
read(cache, A)
snaps: list = []
tc.snap(cache, A, snaps)
check(len(snaps) == 1, "a snapshot is kept at the end of A")
read(cache, STALE)
check(not tc.can_trim(cache), "past the window the cache can't be trimmed as a whole")
kept = tc.trim(cache, A + STALE, len(A), snaps)
check(kept == len(A), f"trimmed back to the end of A (kept {kept})")
got = read(cache, B)
check(mx.allclose(got, ref, atol=1e-4).item(), f"same logits as reading A + B fresh (max diff {mx.abs(got - ref).max().item():.2e})")

# trim to a point between snapshots: back to the snapshot, then the caller reads the rest
cache2 = make_prompt_cache(model)
read(cache2, A)
snaps2: list = []
tc.snap(cache2, A, snaps2)
read(cache2, B + STALE)
kept2 = tc.trim(cache2, A + B + STALE, len(A) + len(B), snaps2)
check(kept2 == len(A), "a trim past the newest snapshot goes back to that snapshot")
got2 = read(cache2, B)
check(mx.allclose(got2, ref, atol=1e-4).item(), "and reading the rest again gives the same logits")
check(tc.trim(cache2, A + B, 5, snaps2) == -1, "no snapshot within the target: -1 (start a fresh cache)")

# the old path: trim_prompt_cache does nothing on this cache
cache3 = make_prompt_cache(model)
read(cache3, A + STALE)
check(trim_prompt_cache(cache3, len(STALE)) == 0, "mlx_lm trim_prompt_cache trims nothing here (the v0.17 bug)")
bad = read(cache3, B)
check(not mx.allclose(bad, ref, atol=1e-4).item(), "so the old path answers with the stale tail in context")

print(f"\n{'all passed' if not fails else str(fails) + ' failed'}")
sys.exit(1 if fails else 0)
