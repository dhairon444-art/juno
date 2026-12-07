"""Checks for server/speech_text.py: what the voice says for written forms it used to misread.
Run: python3 macos/Juno/tools/test_speech_text.py   (needs numpy only)"""
import datetime as dt
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "server"))
from speech_text import pause_after, speakable, trim_silence  # noqa: E402

TODAY = dt.date(2026, 12, 7)
CASES = [
    ("It's 10:30 now.", "It's 10 30 now."),
    ("Meet at 9:05am.", "Meet at 9 oh 5 AM."),
    ("Dinner at 7pm.", "Dinner at 7 PM."),
    ("The call is at 14:00.", "The call is at 14 o'clock."),
    ("Due 2026-12-09.", "Due 9th of December."),
    ("Since 2025-03-01.", "Since 1st of March 2025."),
    ("Paid on 7/12/2026.", "Paid on 7th of December."),
    ("Meet on Dec 7th at 3pm.", "Meet on December 7th at 3 PM."),
    ("Back on 12 Jan.", "Back on 12 January."),
    ("Call 0412 345 678 today.", "Call 0 4 1 2, 3 4 5, 6 7 8 today."),
    ("Ring +61 2 9876 5432.", "Ring plus 6 1, 2, 9 8 7 6, 5 4 3 2."),
    ("It's 21°C and 3-5 days away.", "It's 21 degrees and 3 to 5 days away."),
    ("Costs $12.50, about 15% off.", "Costs $12.50, about 15% off."),
    ("Rust vs Go, e.g. for servers.", "Rust versus Go, for example, for servers."),
    ("See https://www.example.com/help?x=1 for more.", "See example dot com for more."),
    ("Email sam@example.com.au please.", "Email sam at example dot com dot au please."),
    ("Juno v0.7.1 → 0.8", "Juno version 0 point 7 point 1 to 0.8"),
    ("Salt & pepper, #1 pick.", "Salt and pepper, number 1 pick."),
    ("Use **bold** and the `code`.", "Use bold and the code."),
    ("Go (the language) is simpler.", "Go, the language, is simpler."),
    ("A 16GB laptop at 120 km/h.", "A 16 gigabytes laptop at 120 kilometres an hour."),
    ("Answer: yes/no.", "Answer: yes or no."),
    ("~20 minutes", "about 20 minutes"),
    ("A/B testing over TCP/IP.", "A B testing over TCP IP."),
    ("That's it :)", "That's it"),
    ("In 2-3 weeks.", "In 2 to 3 weeks."),
    ("COVID-19 rules, Mr. Smith.", "COVID-19 rules, Mr. Smith."),
    ("The year 2026 cost 1,000 dollars.", "The year 2026 cost 1,000 dollars."),
    ("Wait... really?", "Wait... really?"),
    ("More at https://www.vicroads.vic.gov.au/safety.", "More at vicroads dot vic dot gov dot au."),
]
fails = 0
for raw, want in CASES:
    got = speakable(raw, TODAY)
    if got != want:
        fails += 1
        print(f"FAIL {raw!r}\n  got  {got!r}\n  want {want!r}")
assert pause_after("Hi,") < pause_after("Done.") < pause_after("Really?")
pcm = np.concatenate([np.zeros(7200), np.ones(2400) * 0.5, np.zeros(12000)]).astype(np.float32)
t = trim_silence(pcm, 24000, lead=True, tail=True)
assert 2400 <= t.size <= 2400 + int(0.09 * 24000), t.size
print(f"{len(CASES) - fails}/{len(CASES)} speakable cases pass; pauses and trimming pass" if not fails else f"{fails} FAILED")
sys.exit(1 if fails else 0)
