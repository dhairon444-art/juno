"""Offline checks for server/brief.py (v0.18 talker + analyst): change lines, the talker's note, new-subject
detection and the analyst's input. No model, no network.

    python tools/test_brief.py
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "server"))
from brief import (LEAD_RULE, MAX_HISTORY_CHARS, NEW_TOPIC_NOTE, Brief, analyst_input, is_new_topic,  # noqa: E402
                   talker_note)

fails = 0


def check(cond, what):
    global fails
    print(("ok   " if cond else "FAIL ") + what)
    fails += not cond


b = Brief()
check(b.empty(), "a new brief is empty")
n = b.apply("TOPIC: Two-week Japan trip in April, where to stay\nOWNER: wants a calm trip\n"
            "OPEN: Kyoto or Osaka? · rail pass?\nNEXT: ask whether evenings should be quiet or lively\n"
            "nonsense line\nFOO: ignored\nEND\nAVOID: after END is ignored", turn=1, by="cloud", ms=900)
check(n == 4, f"four known lines applied (got {n})")
check(b.f.get("AVOID") is None, "lines after END are ignored")
check(b.version == 1 and b.turn == 1 and b.by == "cloud", "version, turn and author recorded")
check(b.apply("END", turn=2, by="cloud") == 0 and b.turn == 1, "END alone changes nothing (turn stays)")
check(b.apply("OWNER: -", turn=2, by="local") == 1 and not b.f["OWNER"], "'LABEL: -' clears a line")
check(len(b.apply("FACTS: " + "x" * 400, 3, "cloud") and b.f["FACTS"]) <= 140, "a long line is capped")

note = talker_note(b, owner_turn=3, new_topic=False)
check(note.startswith("\n\n(") and note.endswith(")"), "the note is a bracketed hint after a blank line")
check("topic: Two-week Japan" in note and "next: ask whether" in note, "the note carries TOPIC and NEXT")
check("FACTS" not in note and "facts:" not in note, "FACTS stays with the analyst (not in the talker's note)")
check(LEAD_RULE in note, "the note asks for one short spoken lead sentence")
old = talker_note(b, owner_turn=9, new_topic=False)
check(NEW_TOPIC_NOTE[:20] in old, "a brief older than two turns is not shown")
check(NEW_TOPIC_NOTE[:20] in talker_note(Brief(), 1, False), "no brief yet: the new-subject rule")
check(NEW_TOPIC_NOTE[:20] in talker_note(b, 3, True), "a new subject: the new-subject rule")
check("explanation" in talker_note(b, 3, True, "Explain how a heat pump works"), "an explain request gets a real explanation")
check("explanation" not in talker_note(b, 3, True, "What's for dinner?"), "a plain question keeps the short rule")

check(not is_new_topic("Why is that?", b), "a follow-up question is not a new subject")
check(not is_new_topic("And what about Osaka hotels in April?", b), "'and what about' is a follow-up")
check(not is_new_topic("Which part of Kyoto is quietest in April for a calm trip?", b), "shared words: same subject")
check(is_new_topic("Can you explain how a heat pump works in winter?", b), "unrelated words: new subject")
check(is_new_topic("Tell me a fact about octopuses", Brief()), "an empty brief: everything is new")


def fake_embed(xs):
    import numpy as np
    v = [np.array([1.0, 0.0]) if "pump" in x else np.array([0.0, 1.0]) for x in xs]
    return np.stack(v)


check(is_new_topic("Can you explain how a heat pump works in winter?", b, fake_embed), "embedder: far apart = new")
b2 = Brief()
b2.apply("TOPIC: heat pump running costs", 1, "local")
check(not is_new_topic("Is a heat pump cheaper than gas heating overall?", b2, fake_embed), "embedder: close = same")

turns = [("user", "hello " * 50), ("assistant", "reply " * 300)] * 10 + [("user", "the newest question?")]
inp = analyst_input(b, turns)
check(inp.rstrip().endswith("Changes:") and "the newest question?" in inp, "the analyst sees the newest turn")
check(len(inp) < MAX_HISTORY_CHARS + 1200, f"the analyst input is capped ({len(inp)} chars)")
check("Current brief:" in inp and "TOPIC:" in inp, "the analyst sees the current brief")

print(f"\n{'all passed' if not fails else str(fails) + ' failed'}")
sys.exit(1 if fails else 0)
