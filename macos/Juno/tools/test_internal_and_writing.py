"""v0.15.0: writing requests never go to filing; internal notes are never spoken or shown.

    python test_internal_and_writing.py
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "server"))
from juno_tools import is_writing_request, strip_internal  # noqa: E402

WRITING = [
    "Help me write an email to the recruiter",
    "help me write an email to the recruiter",
    "Can you help me draft a reply to Sam?",
    "Juno, could you write a cover letter for this job",
    "Please proofread this message",
    "I'd like you to rewrite my LinkedIn summary",
    "Let's write a thank-you note to my manager",
    "Reply to the recruiter's email saying I'm available Monday",
]
FILING = [
    "Remind me to write an email to the recruiter tomorrow",
    "I need to email the recruiter by Friday",
    "Buy milk and call mum",
    "Don't forget the dentist appointment on Tuesday",
    "Add write the report to my to-do list",
]
INTERNAL = [
    ("No fact-check needed here. I'm doing well, thanks for asking!", "I'm doing well, thanks for asking!"),
    ("(No fact-check needed here.) I'm good, how about you?", "I'm good, how about you?"),
    ("No fact-check needed here: I'm doing great.", "I'm doing great."),
    ("I'm doing well. No web search needed for this turn.", "I'm doing well."),
    ("(No web search needed for this turn: answer from your own knowledge.) Hi there!", "Hi there!"),
    ("Fact-check not needed here — all good on my side!", "all good on my side!"),
    ("Fact-check: skipped (small talk). I'm well.", "I'm well."),
]
KEEP = [
    "I'm doing well, thanks for asking!",
    "I checked online: the store opens at 9.",
    "A fact-check of that claim found it was false.",
    "Do you want me to search the web for flights?",
    "Line one\nLine two\n",
]

bad = 0
for t in WRITING:
    if not is_writing_request(t):
        bad += 1
        print("MISSED writing:", t)
for t in FILING:
    if is_writing_request(t):
        bad += 1
        print("WRONG writing (should file):", t)
for t, want in INTERNAL:
    got = strip_internal(t).strip()
    if got != want:
        bad += 1
        print(f"STRIP {t!r} -> {got!r}, want {want!r}")
for t in KEEP:
    if strip_internal(t) != t:
        bad += 1
        print(f"CHANGED {t!r} -> {strip_internal(t)!r}")
n = len(WRITING) + len(FILING) + len(INTERNAL) + len(KEEP)
print(f"{n - bad}/{n} passed")
sys.exit(1 if bad else 0)
