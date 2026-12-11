"""Offline check: replies that wrongly deny internet access are caught; ordinary refusals are not.
Run: python3 macos/Juno/tools/test_net_denial.py"""
import sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "server"))
from juno_tools import net_denial  # noqa: E402

CASES = [("I can't access the live internet, but here's what I know.", True), ("I don't have real-time information about today's news.", True),
         ("I cannot browse the web right now.", True), ("I can't check the news for you.", True), ("I don't have live internet access.", True),
         ("I can't open that file.", False), ("I can't help with that.", False), ("I don't have access to your email.", False),
         ("The search was slow this time; want me to try again?", False)]
bad = [t for t, want in CASES if net_denial(t) != want]
for t in bad: print("FAIL", t)
print(f"{len(CASES) - len(bad)}/{len(CASES)} pass"); sys.exit(1 if bad else 0)
