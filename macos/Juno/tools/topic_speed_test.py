"""Short GPU check of the v0.12 topic-map update on a scratch talker (never the running Juno).

Runs TopicJob over a six-turn sample talk the way the engine does (idle steps, own cache) and prints per
update: new prompt tokens, output tokens, GPU time, the longest single step (the most a reply could wait),
and the lines the talker wrote. Usage: python tools/topic_speed_test.py [model]"""
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "server"))
from topic_map import TopicJob, TopicMap  # noqa: E402

TALK = [
    ("I want to plan two weeks in Japan in April.",
     "Nice. April is cherry blossom season, so timing and where you stay matter most. Want to start with when to go, "
     "where to base yourself, or a budget?"),
    ("When do the cherry blossoms peak?",
     "In Tokyo and Kyoto it is usually late March to early April. It moves a week either way each year, so watch the "
     "forecasts from February."),
    ("Should I base myself in Tokyo or Kyoto?",
     "Tokyo is the big city with more hotels and nightlife; Kyoto is temples and a slower pace, and books up fast in "
     "April. Many people split the trip between the two."),
    ("Is the JR pass worth it?",
     "Only if you take more than one long train trip, like Tokyo to Kyoto and back with a side trip. For city travel "
     "a Suica card is simpler."),
    ("What's a rough budget?",
     "Think in three parts: hotels, which cost most in April, food, and trains. I can work out numbers once the "
     "route is set."),
    ("Let's split it: week one Tokyo, week two Kyoto.",
     "Good plan. Week one in Tokyo, then the train to Kyoto for week two. Nara is an easy day trip from Kyoto, and "
     "Hakone fits between them."),
]


def main() -> int:
    import mlx.core as mx
    from mlx_lm import load
    from mlx_lm.models.cache import can_trim_prompt_cache, make_prompt_cache, trim_prompt_cache
    repo = next((a for a in sys.argv[1:] if not a.endswith(".json")), "mlx-community/Qwen3-4B-Instruct-2507-4bit")
    dump = next((a for a in sys.argv[1:] if a.endswith(".json")), None)   # the final map event, for -JunoDemoTopics
    t0 = time.time()
    lm, tok = load(repo)
    print(f"loaded {repo} in {time.time() - t0:.1f}s, {mx.get_active_memory() / 1e9:.2f} GB active")
    base = mx.get_active_memory()
    job = TopicJob(lm, tok, make_prompt_cache, trim_prompt_cache, can_trim_prompt_cache)
    tm = TopicMap()
    rows = []
    for user, reply in TALK:
        stats, box = {}, {}

        def early(t):   # v0.13: topic lines land first, as in the engine
            box["early"] = t
            tm.apply(t, user, reply)
        gen = job.steps(tm, [(user, reply)], lambda: True, lambda: True, lambda t: box.setdefault("text", t), stats,
                        early=early)
        longest, n_steps, steps = 0.0, 0, []
        while True:
            s0 = time.perf_counter()
            try:
                next(gen)
            except StopIteration:
                break
            finally:
                steps.append(round((time.perf_counter() - s0) * 1000))
                longest = max(longest, time.perf_counter() - s0)
                n_steps += 1
        if "early" in box:
            tm.extend(box.get("text", "")[len(box["early"]):])
        else:
            tm.apply(box.get("text", ""), user, reply)
        rows.append((stats, longest, n_steps))
        print(f"\nturn {tm.turn}: prompt {stats['prompt']} new (+{stats['prefix']} fixed, cached={stats['cached']}), "
              f"{stats['out']} out, gpu {stats['busy_ms']:.0f} ms, wall {stats['wall_ms']:.0f} ms, "
              f"{n_steps} steps, longest step {longest * 1000:.0f} ms, topics at "
              f"{stats.get('early_ms', stats['wall_ms']):.0f} ms, style {tm.style()} ({tm.reason})")
        print(f"  steps ms: {steps}")
        print("  " + box.get("text", "").strip().replace("\n", "\n  "))
    print(f"\ncache + activations above the weights: {(mx.get_peak_memory() - base) / 1e6:.0f} MB peak")
    gpu = sorted(r[0]["busy_ms"] for r in rows[1:])
    print(f"median gpu per update (turns 2-6): {gpu[len(gpu) // 2]:.0f} ms; longest single step: "
          f"{max(r[1] for r in rows) * 1000:.0f} ms")
    if dump:
        import json
        Path(dump).write_text(json.dumps(tm.event()))
    early = sorted(r[0].get("early_ms", r[0]["wall_ms"]) for r in rows[1:])
    print(f"median topics-ready (turns 2-6): {early[len(early) // 2]:.0f} ms; median out tokens: "
          f"{sorted(r[0]['out'] for r in rows[1:])[2]}; median new prompt: {sorted(r[0]['prompt'] for r in rows[1:])[2]}")
    print("\nfinal outline:")
    for r in tm.outline():
        print("  " + "  " * r["depth"] + ("●" if r["status"] != "sug" else "○") + " " + r["label"]
              + (f"  [{r['key']}]" if r.get("key") else ""))
        for d in r.get("details", []):
            print("  " + "  " * r["depth"] + f"    {d['k']} {d['t']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
