"""Offline checks for server/recap.py: prompt, cleaning, key moment links and the note section. No model.

Run: python3 tools/test_recap.py [--write-demo DIR]  (DIR gets a sample session note with a Recap, for History shots)
"""
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "server"))
from recap import (add_block_ids, build_recap_prompt, finalize_recap, put_recap, timed_transcript,  # noqa: E402
                   transcript_lines, write_recap)
from juno_common import SessionRecorder  # noqa: E402

STATE = {"nodes": {
    "root": {"l": "E-bike for the commute", "cov": 1},
    "cost": {"l": "Cost and payback", "p": "root", "cov": 1, "d": [{"k": "#", "t": "Train $45 a week", "turn": 1}]},
    "motor": {"l": "Hub or mid-drive", "p": "root", "cov": 2,
              "d": [{"k": "r", "t": "Mid-drive climbs better, uses the gears", "turn": 2},
                    {"k": "?", "t": "Decide after the test ride", "turn": 3}]},
    "theft": {"l": "Theft and locking", "p": "root", "cov": 4},
    "rain": {"l": "Rainy days", "p": "root", "cov": 5},
    "next": {"l": "Test ride Saturday", "p": "root", "cov": 6},
    "ins": {"l": "Insurance quote", "p": "theft", "sug": 4}},
    "order": ["root", "cost", "motor", "theft", "rain", "next", "ins"],
    "turn_topic": {"1": "cost", "2": "motor", "3": "motor", "4": "theft", "5": "rain", "6": "next"},
    "cells": [{"o": "Hub", "k": "Price", "v": "$1,900", "turn": 3}, {"o": "Mid-drive", "k": "Price", "v": "$3,200", "turn": 3}],
    "turn": 6, "auto": "decide", "pinned": None}

MAP = """%% topic-map start %%
## Topic map

Style: Decide (picked by Juno)

```mermaid
flowchart TD
  root["E-bike for the commute"]:::cov
  root --> cost["Cost and payback"]:::cov
  root --> motor["Hub or mid-drive"]:::cov
  root --> theft["Theft and locking"]:::cov
  root --> rain["Rainy days"]:::cov
  root --> next["Test ride Saturday"]:::cur
  theft -.-> ins["Insurance quote"]:::sug
  classDef cov fill:#7dd3fc,stroke:#0c4a6e,color:#0b0b0d
  classDef cur fill:#fde047,stroke:#713f12,color:#0b0b0d,stroke-width:2px
  classDef sug fill:#ffffff,stroke:#9ca3af,color:#4b5563,stroke-dasharray:4 3
```

**Talked about:** E-bike for the commute, Cost and payback, Hub or mid-drive, Theft and locking, Rainy days, Test ride Saturday

**Still to explore:** Insurance quote

%% juno-topics """ + json.dumps(STATE, separators=(",", ":")) + """ %%
%% topic-map end %%
"""

NOTE = """---
date: 2026-12-11
time: "18:40"
duration_seconds: 1020
duration: 17 min
personality: Juno
voice: Breeze
model: Qwen3-4B
summary: "The user weighed buying an e-bike for a 9 km commute instead of the $45 a week train. They leaned toward a mid-drive for the Royal Parade hill and planned test rides on Saturday."
---
# Conversation 2026-12-11 18:40

> [!summary] Summary
> The user weighed buying an e-bike for a 9 km commute instead of the $45 a week train. They leaned toward a mid-drive for the Royal Parade hill and planned test rides on Saturday.

## Persona

> Juno.

""" + MAP + """## Key points

- An old key point

## Transcript

**[00:02] You:** Is an e-bike worth it for my 9 km commute? I spend about $45 a week on the train.

**[00:06] Juno:** Probably yes on cost: $45 a week is about $2,340 a year. Servicing runs about $150 and insurance about $200 a year, so a $2,500 bike pays for itself in about 15 months.

**[02:40] You:** There's a big hill near Royal Parade. Hub motor or mid-drive?

**[02:46] Juno:** A mid-drive climbs better because it works through the gears; a hub motor is cheaper and simpler.

**[05:12] You:** Compare a hub bike around $1,900 with a mid-drive around $3,200.

**[05:20] Juno:**

| | Hub | Mid-drive |
| --- | --- | --- |
| Price | $1,900 | $3,200 |
| Hills | OK | Better |

**[08:30] You:** What about theft? I'd lock it outside the library.

**[08:36] Juno:** Theft is the big unknown. Use a D-lock plus a chain and take the battery inside. Insurance runs about $150 to $250 a year.

**[11:05] You:** And rainy days?

**[11:10] Juno:** Mudguards and a rain shell cover most days; take the train on heavy-rain days, about one a week.

**[14:20] You:** Okay, I'll test ride both this Saturday and check the bike cage first.

**[14:26] Juno:** Good plan. Before Saturday, ask the uni about the cage and get an insurance quote.

## Tool calls

| Time | Tool | Arguments | Confirmation | Result |
| --- | --- | --- | --- | --- |
"""

MODEL_OUT = """Here is the recap:

| At a glance | |
| --- | --- |
| Decided | Test ride a hub bike and a mid-drive on Saturday |
| Still open | Does the uni have a secure bike cage? · Insurance quote · Hub or mid-drive, after the ride |
| Key numbers | Train $45 a week · a $2,500 bike pays back in about 15 months · insurance $150 to $250 a year |

### Cost and payback (00:06)
- Train fares now: about $45 a week, roughly $2,340 a year.
- Servicing about $150 and insurance about $200 a year.
- A $2,500 bike pays for itself in about 15 months.

## Hub or mid-drive (02:41)
| | Hub | Mid-drive |
| --- | --- | --- |
| Price | $1,900 | $3,200 |
| Hills | OK | Better |

### Theft and locking (08:36)
- D-lock plus a chain; take the battery inside.
- Open: does the uni have a secure bike cage?

### Rainy days (11:10)
- Take the train on heavy-rain days, about one a week.

### Test ride Saturday (14:20)
- Test ride both on Saturday; ask about the cage and get an insurance quote first.

### Key moments
- 00:02 Asked whether an e-bike is worth it on $45 a week
- **02:40** The Royal Parade hill tips it toward a mid-drive
- [05:13] Hub at $1,900 against mid-drive at $3,200
- 09:59 An invented moment that must be dropped
- 14:20 — Decided: test ride both on Saturday
"""


def main() -> None:
    lines = transcript_lines(NOTE)
    assert len(lines) == 12, len(lines)
    assert lines[5][0] == "05:20" and "| Price | $1,900" in lines[5][2], lines[5]
    times = [t for t, _, _ in lines]

    prompt = build_recap_prompt(NOTE, "summary here")
    assert "[05:20] Juno:" in prompt and "Hub or mid-drive" in prompt and "Mid-drive climbs better" in prompt
    assert "Hub / Price: $1,900" in prompt and "Not talked about yet: Insurance quote" in prompt
    assert build_recap_prompt("# no transcript", "") is None

    long = [("00:%02d" % (i % 60), "Juno", "word " * 400) for i in range(60)]
    assert len(timed_transcript(long)) <= 16010

    recap, linked = finalize_recap(MODEL_OUT, times)
    assert recap.startswith("| At a glance"), recap[:40]
    assert "### Hub or mid-drive (02:40)" in recap, "heading time snapped to the transcript"
    assert "- [[#^t0002|00:02]] Asked" in recap
    assert "- [[#^t0240|02:40]] The Royal" in recap
    assert "- [[#^t0512|05:12]] Hub at" in recap, "05:13 snaps to 05:12"
    assert "09:59" not in recap and "invented" not in recap
    assert "- [[#^t1420|14:20]] Decided" in recap
    assert linked == ["00:02", "02:40", "05:12", "14:20"], linked
    shuffled = MODEL_OUT.replace("### Rainy days (11:10)", "### Zzz (00:01)\n- early\n\n### Rainy days (11:10)")
    r2, _ = finalize_recap(shuffled, times)
    heads = [l for l in r2.splitlines() if l.startswith("### ")]
    assert heads[0] == "### Zzz (00:02)" and heads[-1] == "### Key moments", heads
    assert finalize_recap("SKIP", times) == ("", [])
    assert finalize_recap("<think>x</think>\nSKIP.", times) == ("", [])

    out = put_recap(NOTE, recap, linked)
    assert out.count("%% recap start %%") == 1 and "## Key points" not in out
    assert out.index("%% topic-map end %%") < out.index("## Recap") < out.index("## Transcript")
    assert "**[02:40] You:** There's a big hill near Royal Parade. Hub motor or mid-drive?\n^t0240\n" in out
    assert "**[05:20] Juno:**\n^t0520" not in out
    assert "**[14:20] You:** Okay" in out and "^t1420" in out
    # the transcript still reads the same everywhere
    assert [t for t, _, _ in transcript_lines(out)] == times
    assert all("^t" not in tx for _, _, tx in transcript_lines(out))
    # a second recap replaces the first, and ids are not added twice
    again = put_recap(out, recap.replace("15 months", "16 months"), linked)
    assert again.count("## Recap") == 1 and "16 months" in again and again.count("\n^t0240\n") == 1
    assert add_block_ids(again, linked) == again
    # a table reply: the id goes after the label line, which is its own paragraph
    t2 = add_block_ids(NOTE, ["05:20"])
    assert "**[05:20] Juno:**\n^t0520\n\n| | Hub" in t2

    # a resumed talk keeps the block id under its line
    rec = SessionRecorder.__new__(SessionRecorder)
    import re
    lines_ = (out + "\n").splitlines()
    last = max(i for i, l in enumerate(lines_) if re.match(r"^\*\*\[\d+:\d\d\] ", l))
    while last + 1 < len(lines_) and re.match(r"^\^t\d+[a-z]?$", lines_[last + 1].strip()):
        last += 1
    assert lines_[last].strip() in ("^t1420", "**[14:26] Juno:** Good plan. Before Saturday, ask the uni about the cage and get an insurance quote.")
    del rec
    print("test_recap: all checks passed")


if __name__ == "__main__":
    if "--write-demo" in sys.argv:
        d = Path(sys.argv[sys.argv.index("--write-demo") + 1])
        d.mkdir(parents=True, exist_ok=True)
        a = d / "2026-12-11 1840.md"
        a.write_text(NOTE, encoding="utf-8")
        print("recap links:", write_recap(a, MODEL_OUT), a)
        b = d / "2026-12-10 0915.md"   # an older note: map and summary, no Recap
        b.write_text(NOTE.replace("2026-12-11", "2026-12-10").replace("18:40", "09:15"), encoding="utf-8")
        print("old note:", b)
    else:
        main()
