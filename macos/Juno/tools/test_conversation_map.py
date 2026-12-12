"""Offline checks for server/conversation_map.py (v0.17 Conversation map extras). No model, no GPU.

    python3 macos/Juno/tools/test_conversation_map.py
"""
import json
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "server"))
import conversation_map as cm  # noqa: E402

STATE = {"nodes": {
    "root": {"l": "Today's news", "p": None, "sug": 1, "cov": 1, "d": [{"k": "r", "t": "No real-time news access", "turn": 1}]},
    "sources": {"l": "News sources", "p": "root", "sug": 1},
    "employment": {"l": "Employment market", "p": "root", "sug": 2, "cov": 2},
    "unemployment": {"l": "Unemployment rate", "p": "employment", "sug": 2, "cov": 2}},
    "order": ["root", "sources", "employment", "unemployment"], "turn_topic": {"1": "root", "2": "employment"},
    "cells": [], "turn": 2}

NOTE = f"""---
date: 2026-12-12
---
# Juno session

%% topic-map start %%
## Conversation map

%% juno-topics {json.dumps(STATE)} %%
%% topic-map end %%
## Transcript

**[00:02] You:** Hello. Can you update me with today's news?

**[00:55] Juno:** I don't have real-time news access.

**[02:56] You:** i m looking for news regarding employment in au

**[02:58] Juno:** The Australian employment market remains strong, with unemployment staying below 4.9%.
"""

OUT = """Here you go:
{"subjects": ["job market", "News", "Job Market"],
 "aim": "Understand the Australian job market for marketing roles",
 "ladders": [{"topic": "employment market",
   "why": [{"t": "See how hard the market is for marketing jobs", "src": "inferred"},
           {"t": "Plan the job search", "src": "said 02:56"},
           {"t": "Plan the job search", "src": "memory"},
           {"t": "Land a junior brand strategy role in Sydney", "src": "memory"},
           {"t": "Why brand strategy rather than other marketing roles?", "src": "ask"},
           {"t": "sixth rung is dropped", "src": "inferred"}],
   "how": [{"t": "Find the industries hiring marketing skills", "src": "said 2:58", "kids": ["Jobs and Skills Report", "a", "b", "c"]},
           {"t": "Sharpen the application", "src": "memory"},
           {"t": "Track the numbers monthly?", "src": "ask"},
           {"t": "fourth branch dropped", "src": "ask"}]}],
 "next": [{"q": "Unemployment rate", "why": "already covered", "from": "x"},
          {"q": "Which industries want digital and marketing skills?", "why": "You asked at 06:26", "from": "From the talk"},
          {"q": "Trusted sources for job-market news", "why": "No live feed", "from": "Still open in the note"},
          {"q": "What these numbers mean for junior roles in Sydney", "why": "Ties the figures to your search", "from": "From your goal in memory"},
          {"q": "a fourth one", "why": "", "from": ""}]}
trailing words"""


CUT = """{"subjects": ["Job market"],
 "aim": "Understand the Australian job market for marketing roles",
 "ladders": [{"topic": "employment market",
   "why": [{"t": "See how hard the market is for marketing jobs", "src": "inferred"},
           {"t": "Plan the job search", "src": "said 02:56"}],
   "how": [{"t": "Find the industries hiring marketing skills", "src": "said 02:58", "kids": ["Jobs and Skills Report"]},
           {"t": "Sharpen the appli"""


def main() -> None:
    p = cm.build_prompt(NOTE, None, ["Job market"])
    assert p and "Employment market" in p and "[02:56] You:" in p and "Job market" in p, "prompt has the map, times and subjects"
    assert cm.build_prompt("no map here", None) is None

    ex = cm.parse_output(OUT, NOTE)
    assert ex is not None
    assert ex["subjects"] == ["Job market", "News"], ex["subjects"]   # deduped (case), capped at 2, capitalised
    lad = ex["ladders"][0]
    assert lad["topic"] == "Employment market", lad["topic"]          # snapped to the map's own label
    assert len(lad["why"]) == 4, lad["why"]                            # duplicate rung dropped, capped at 5 read
    assert lad["why"][1]["src"] == "said 02:56"
    assert lad["why"][3]["src"] == "ask"
    assert len(lad["how"]) == 3 and len(lad["how"][0]["kids"]) == 3
    assert lad["how"][0]["src"] == "said 02:58", lad["how"][0]["src"]  # "2:58" padded to the transcript time
    assert lad["how"][1]["src"] == "memory"
    assert [n["q"] for n in ex["next"]][0].startswith("Which industries"), ex["next"]   # covered topic skipped
    assert len(ex["next"]) == 3

    assert cm.parse_output('{"skip": true}', NOTE) is None
    assert cm.parse_output("not json", NOTE) is None

    # v0.19: a reply cut off by the token cap (0.18.0 wrote a skip marker for it) keeps its complete parts.
    kind, obj = cm.classify(CUT)
    assert kind == "cut", kind
    cut = cm.parse_output(CUT, NOTE)
    assert cut["subjects"] == ["Job market"] and cut["aim"].startswith("Understand")
    assert len(cut["ladders"]) == 1 and len(cut["ladders"][0]["why"]) == 2, cut["ladders"]
    assert [h["t"] for h in cut["ladders"][0]["how"]] == ["Find the industries hiring marketing skills"]
    # Cut inside the first string: nothing usable, which is a parse failure, not the model's skip.
    assert cm.classify('{"subjects": ["Job mar')[0] == "parse"
    assert cm.classify('Here: {"skip": true}')[0] == "skip"
    assert cm.classify("```json\n" + OUT[OUT.index("{"):] + "\n```")[0] == "ok"
    # Every cut point of a full reply either parses or is a parse failure; none raises.
    full = OUT[OUT.index("{"):]
    for i in range(1, len(full)):
        k, _ = cm.classify(full[:i])
        assert k in ("cut", "parse", "ok"), (i, k)

    # A "said" time that is not in the transcript is not trusted.
    bad = cm.parse_output('{"ladders":[{"topic":"x","why":[{"t":"a reason","src":"said 09:99"}]}]}', NOTE)
    assert bad["ladders"][0]["why"][0]["src"] == "inferred"

    with tempfile.TemporaryDirectory() as d:
        sessions = Path(d) / "Sessions"
        sessions.mkdir()
        note = sessions / "2026-12-12 1524.md"
        note.write_text(NOTE, encoding="utf-8")
        assert cm.backlog(sessions) == [note]
        assert cm.write_extra(note, OUT) == "ok"
        text = note.read_text(encoding="utf-8")
        assert text.count(cm.START) == 1 and text.index(cm.START) < text.index("## Transcript")
        assert cm.read_extra(text)["subjects"] == ["Job market", "News"]
        assert cm.backlog(sessions) == []
        assert cm.known_subjects(sessions) == ["Job market", "News"]
        # Written again: replaced, not added.
        cm.write_extra(note, OUT.replace("\"job market\", ", "\"careers\", "))
        text = note.read_text(encoding="utf-8")
        assert text.count(cm.START) == 1 and cm.read_extra(text)["subjects"][0] == "Careers"
        # Nothing worth adding: a skip marker, so the quiet-moment backfill does not ask again.
        other = sessions / "2026-12-12 0100.md"
        other.write_text(NOTE, encoding="utf-8")
        assert cm.write_extra(other, '{"skip": true}') == "skip"
        assert cm.read_extra(other.read_text(encoding="utf-8")) == {"v": 1, "skip": True, "by": "model"}
        assert cm.backlog(sessions) == []
        # v0.19: a reply with no readable JSON is a failed try, not a skip: the backfill tries again, twice at most.
        bad_ = sessions / "2026-12-12 0200.md"
        bad_.write_text(NOTE, encoding="utf-8")
        assert cm.write_extra(bad_, "Sorry, I cannot") == "parse"
        assert cm.read_extra(bad_.read_text(encoding="utf-8"))["failed"] == 1
        assert bad_ in cm.backlog(sessions, limit=5)
        assert cm.write_extra(bad_, '{"ladders": [{"topic"') == "parse"
        assert cm.read_extra(bad_.read_text(encoding="utf-8"))["failed"] == 2
        assert bad_ not in cm.backlog(sessions, limit=5)
        # A cut-off reply is written from its complete parts.
        assert cm.write_extra(bad_, CUT) == "cut"
        assert cm.read_extra(bad_.read_text(encoding="utf-8"))["ladders"]
        # A bare skip marker from 0.17/0.18 on a talk with a real topic map is tried once more.
        old_ = sessions / "2026-12-12 0300.md"
        old_.write_text(cm.put_extra(NOTE, {"v": 1, "skip": True}), encoding="utf-8")
        assert old_ in cm.backlog(sessions, limit=5)
        cm.write_extra(old_, '{"skip": true}')
        assert old_ not in cm.backlog(sessions, limit=5)
        # The transcript and the topic map are untouched.
        assert "**[02:58] Juno:**" in text and "%% juno-topics " in text
    print("test_conversation_map: all checks passed")


if __name__ == "__main__":
    main()
