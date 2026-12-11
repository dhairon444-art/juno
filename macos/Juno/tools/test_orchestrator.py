"""v0.10 orchestrator rules, no model and no GPU: python test_orchestrator.py

Every prompt in route_set.json must be routed as labelled or left 'unsure' (then the talker's one forward pass
decides, which needs the model and is measured by route_speed_test.py). Rules must take well under 1 ms.
"""
from __future__ import annotations

import json
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "server"))
from orchestrator import (classify, classify_rules, heading_for_call, heading_for_result, override_only,  # noqa: E402
                          thought_headings)
from juno_tools import ACT_ASK  # noqa: E402

EXTRA = [
    ("Hey, can you recap what we have to do based on reminders?", "talker"),
    ("Hey, is my voice audible for you and can you update me with today's news?", "talker"),
    ("What's on my calendar tomorrow?", "talker"),
    ("Remind me to call UTS at nine", "talker"),
    ("Help me plan my week around my calendar", "thinker"),
    ("Find Power BI jobs in Sydney and compare the top three", "talker"),   # v0.10.2: search first, on the talker
    ("Just go on the web and check uh which sim card product is gi giving the best deal.", "talker"),
    ("check online which SIM card provider has the best deal, with a number of my choice", "talker"),
    ("Why do interest rates affect house prices?", "thinker"),
    ("Think harder", "thinker"),
    ("Quick answer: is a tomato a fruit?", "talker"),
]


def main() -> int:
    items = json.loads((HERE / "route_set.json").read_text()) + EXTRA
    wrong, unsure = [], 0
    t0 = time.perf_counter()
    for text, label in items:
        r, kind, why = classify_rules(text, bool(ACT_ASK.search(text)))
        if r is None:
            unsure += 1
        elif r != label:
            wrong.append((text, label, r, why))
    per_ms = (time.perf_counter() - t0) * 1000 / len(items)
    for w in wrong:
        print("WRONG", w)
    print(f"{len(items)} prompts: {len(wrong)} wrong, {unsure} left to the talker; {per_ms:.3f} ms per prompt")
    assert classify("Why is the sky blue?", False)["route"] == "talker"          # no talker given: quick by default
    assert override_only("think harder") and override_only("Okay, think harder about it")
    assert not override_only("think harder about the budget for Tokyo")
    assert heading_for_call("web_search", {"query": "Power BI jobs"}) == "Searching the web: Power BI jobs"
    assert heading_for_call("calendar_events", {}) == "Reading your calendar"
    assert heading_for_call("read_page", {"urls": ["https://www.seek.com.au/jobs"]}) == "Reading seek.com.au"
    assert heading_for_result("web_search", {"ok": True, "summary": "8 sources in 1412 ms"}) == "Comparing 8 sources"
    assert thought_headings("**Weighing the options**\nprose\n## Plan:") == ["Weighing the options", "Plan"]
    return 1 if wrong or per_ms > 1 else 0


if __name__ == "__main__":
    sys.exit(main())
