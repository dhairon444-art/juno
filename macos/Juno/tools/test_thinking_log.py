"""v0.17.1 thinking shows thoughts, not commands (owner, 12 Dec 2026). No model, no GPU:

    python test_thinking_log.py                       # the checks
    python test_thinking_log.py --demo-events out.json  # also write a demo turn for -JunoDemoEvents screenshots

Checks that the thinking pop-up and the session note's Thinking section get Juno's reasoning in plain words:
no model tags, no tool calls drafted inside the reasoning, no JSON, tool steps as one plain line, and engine
notes (router, detector) filed under a separate Engine log instead of Thinking.
"""
from __future__ import annotations

import json
import re
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "server"))
from thinking_log import clean_thought, is_engine, plain_call, plain_entry, plain_result  # noqa: E402

RAW = re.compile(r"[{}<>]|\"\w+\"\s*:|\w+\(\{|tool_call|channel\|?|^thought\b", re.M)

# What the models really stream as reasoning (Qwen3 thinker; Gemma 4 with its channel name), drafted call included.
QWEN = ("Okay, the user wants Power BI analyst jobs in Sydney. I should search rather than guess.\n\n"
        "<tool_call>\n{\"name\": \"web_search\", \"arguments\": {\"query\": \"Power BI analyst jobs Sydney\"}}\n"
        "</tool_call>\n\nThen I'll compare the top three by salary and fit.")
GEMMA = ("<|channel>thought\n**Checking the claim**\nThe Great Wall is narrow, about 6 m wide. "
         "<|tool_call>call:web_search{query:<|\"|>Great Wall visible from orbit<|\"|>}<tool_call|>"
         "From orbit that is far below what the eye can resolve, so it is likely a myth.")
LOOSE = ('I will call web_search({"query": "SIM deals Australia"}) first.\n'
         'web_search({"query": "SIM deals Australia"})\n{"name": "read_page", "arguments": {"url": "x"}}\n'
         "Then compare prices.")

failures = 0


def check(cond: bool, what: str) -> None:
    global failures
    print(("ok   " if cond else "FAIL ") + what)
    failures += 0 if cond else 1


def stream(text: str, n: int = 3) -> list[str]:
    """What the app is sent while the reasoning streams: the whole reasoning so far, cleaned, every few tokens."""
    out, acc = [], ""
    for i in range(0, len(text), n):
        acc += text[i:i + n]
        out.append(clean_thought(acc))
    return out


for name, raw, keep in [("Qwen", QWEN, ["Power BI analyst jobs in Sydney", "compare the top three"]),
                        ("Gemma", GEMMA, ["Checking the claim", "about 6 m wide", "likely a myth"]),
                        ("loose calls", LOOSE, ["Then compare prices"])]:
    c = clean_thought(raw)
    check(not RAW.search(c), f"{name}: no tags, calls or JSON in the reasoning -> {c!r}")
    check(all(k in c for k in keep), f"{name}: the thoughts themselves are kept")
    bad = [s for s in stream(raw) if RAW.search(s)]
    check(not bad, f"{name}: no markup at any point while it streams" + (f" (first: {bad[0]!r})" if bad else ""))

check(plain_call("web_search", {"query": "Power BI jobs Sydney"}) == "Searching the web for Power BI jobs Sydney",
      "a search reads 'Searching the web for ...'")
check(plain_call("read_page", {"url": "https://www.seek.com.au/jobs"}) == "Reading seek.com.au", "a page read names the site")
check(plain_call("calendar_events", {"start": "2026-12-13"}) == "Reading your calendar", "a calendar call is plain")
check(plain_call("some_new_tool", {"x": 1}) == "Using some new tool", "an unknown tool is still plain words")
check(plain_result("calendar_events", '{"ok": true, "events": []}') == "Done", "a raw JSON result becomes 'Done'")
check(plain_result("web_search", "6 sources in 820 ms") == "6 sources in 820 ms", "a plain summary is kept")
check(plain_entry("call", 'web_search({"query": "Great Wall"})') == "Searching the web for Great Wall",
      "an old-style recorded call is rewritten")
check(is_engine("route") and is_engine("vad") and not is_engine("reasoning") and not is_engine("call"),
      "router and detector notes are engine notes; reasoning and steps are thinking")

# The session note: Thinking has thoughts only; engine notes go to the Engine log (not counted by History).
from juno_common import SessionRecorder  # noqa: E402

with tempfile.TemporaryDirectory() as d:
    r = SessionRecorder(Path(d), "Breeze", "", mode="Juno", model_id="test", assistant="Juno", user_side=True)
    r.thinking = [("10:00:01", "heard", "Find Power BI jobs in Sydney"),
                  ("10:00:01", "route", "Talker: research, a search (rules, 2 ms)"),
                  ("10:00:02", "reasoning", clean_thought(QWEN)),
                  ("10:00:02", "call", plain_call("web_search", {"query": "Power BI analyst jobs Sydney"})),
                  ("10:00:03", "result", plain_result("web_search", "12 results in 1.1 s")),
                  ("10:00:03", "vad", "Possible missed start: speech probability peaked at 0.41")]
    note = r.render(final=True)
    thinking = note.split("> [!abstract]- Thinking", 1)[1].split("> [!info]- Engine log", 1)[0]
    engine = note.split("> [!info]- Engine log", 1)[1]
    steps = [ln for ln in note.splitlines() if ln.startswith("> **")]   # how History counts Thinking steps
    body_ = "\n".join(ln.lstrip("> ") for ln in thinking.splitlines()[2:])
    check(not RAW.search(body_), "the note's Thinking section has no commands or JSON")
    check("Searching the web for Power BI analyst jobs Sydney" in thinking, "the note shows the search in plain words")
    check("Talker:" not in thinking and "speech probability" not in thinking, "engine notes are not under Thinking")
    check("Talker:" in engine and "speech probability" in engine, "engine notes are kept in the Engine log")
    check(len(steps) == 4, f"History counts only the four thinking steps ({len(steps)})")
    if "--show" in sys.argv:
        print(note[note.index("> [!abstract]"):])

if "--demo-events" in sys.argv:
    out = Path(sys.argv[sys.argv.index("--demo-events") + 1])
    evs = [{"t": "trace", "kind": "heard", "text": "Find Power BI analyst jobs in Sydney and compare the top three."},
           {"t": "trace", "kind": "route", "engine": True, "text": "Talker: research, a search (rules, 2 ms)"},
           {"t": "thought", "replace": True, "id": 1, "text": clean_thought(QWEN)},
           {"t": "trace", "kind": "call", "tool": "web_search",
            "text": plain_call("web_search", {"query": "Power BI analyst jobs Sydney"})},
           {"t": "trace", "kind": "result", "tool": "web_search", "text": plain_result("web_search", "12 results in 1.1 s")},
           {"t": "trace", "kind": "call", "tool": "read_page",
            "text": plain_call("read_page", {"url": "https://www.seek.com.au/power-bi-jobs"})}]
    out.write_text(json.dumps(evs, indent=1))
    print("wrote", out)

print(f"\n{'all passed' if not failures else f'{failures} failed'}")
sys.exit(1 if failures else 0)
