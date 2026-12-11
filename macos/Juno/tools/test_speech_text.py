"""Checks for server/speech_text.py: what the voice says for written forms it used to misread.
Run: python3 macos/Juno/tools/test_speech_text.py   (needs numpy only)"""
import datetime as dt
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "server"))
from speech_text import Pacer, gate, paced, pause_after, sounds_unfinished, speakable, trim_silence  # noqa: E402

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
# v0.9.2: a sentence streamed in 0.5 s pieces plays seamlessly: no silence or trimming between pieces,
# the start and end padding cut once, and one pause after the whole chunk.
R = 24000
tone = (0.3 * np.sin(np.arange(R * 2) * 2 * np.pi * 220 / R)).astype(np.float32)
quiet = np.zeros(int(0.1 * R), np.float32)   # a stop consonant inside a word: must be kept
speech = np.concatenate([np.zeros(int(0.3 * R), np.float32), tone[:R], quiet, tone[:R], np.zeros(int(0.4 * R), np.float32)])
pieces = [speech[i:i + R // 2] for i in range(0, speech.size, R // 2)]
out = list(paced(iter(pieces), "Done.", R))
joined = np.concatenate(out)
body = 2 * R + quiet.size
assert body <= joined.size <= body + int((0.03 + 0.05 + pause_after("Done.")) * R) + 1, joined.size
t0 = int(np.flatnonzero(np.abs(joined) > 0.008)[0]) - 1   # the tone's first sample (sin 0 = 0)
assert np.array_equal(joined[t0:t0 + body], speech[int(0.3 * R):int(0.3 * R) + body]), "pieces must join without gaps"
assert len(out) >= 4, "audio must stream, not wait for the whole sentence"
assert list(paced(iter([np.zeros(R, np.float32)]), "Hi.", R)) == []
# A slow voice waits at the start of a sentence (not inside it); a fast one never waits.
pc = Pacer()
assert pc.need_s("ming:US_Emma", "x" * 140, 0.0) == 0.0
pc.observe("breeze:female", 13.0, 10.0)
need = pc.need_s("breeze:female", "x" * 140, 0.0)
assert 2.0 < need < 3.5, need              # 10 s sentence at 1.25x: ~2 s ready first
assert pc.need_s("breeze:female", "x" * 140, 5.0) < need   # audio still playing covers part of it
g = list(gate(iter([np.ones(R // 2, np.float32)] * 6), 1.2, R))
assert [x.size for x in g] == [3 * R // 2, R // 2, R // 2, R // 2], [x.size for x in g]
# v0.10.3 adaptive end of speech: a finished request ends the turn early, a trailing "um"/"and" waits.
for t_ in ["What's the weather tomorrow?", "Remind me to call the bank at ten.", "Thanks.", "Can you give me one tip to sleep better?"]:
    assert not sounds_unfinished(t_), t_
for t_ in ["Remind me to, um.", "I need to buy milk and.", "Hey Juno.", "So,", "What about the", "Okay so", "", "Can you check the..."]:
    assert sounds_unfinished(t_), t_
print(f"{len(CASES) - fails}/{len(CASES)} speakable cases pass; pauses, trimming, seamless streaming and pacing pass" if not fails else f"{fails} FAILED")
sys.exit(1 if fails else 0)
