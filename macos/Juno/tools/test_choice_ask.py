"""v0.14.1 question cards: which replies ask the user to pick in words (and so get turned into an ask_choice card).

    python test_choice_ask.py

The phrasings come from the owner's session notes (Juno asked in speech; no card ever showed) plus the cases
that must stay plain: open questions, yes/no checks, offers of more help."""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "server"))
from juno_tools import TOOL_GUIDE, TOOLS, asks_choice_in_speech  # noqa: E402

ASKS = [
    "Which of those four sites would you like me to check first?",
    "I can check your tasks, but I don't have a specific tasks list. Are you referring to the job applications, the "
    "fitness goal, or perhaps something else?",
    "If you want to check another company, we could look at Officeworks or JB Hi-Fi, or we could refine the search. "
    "What would you like to look at next?",
    "Would you like me to search for something more specific, like marketing roles in Sydney or within a particular industry?",
    "Do you want the cheap prepaid or the postpaid plan?",
    "Want me to save it as Excel or Word?",
    "Here's what I found:\n1. Finder - compares plans\n2. Canstar Blue - ratings\nWhat would you like me to open?",
    "I found two Sams in your contacts. Should I message Sam Lee or Sam Patel?",
    # The scratch engine's weekend-trip reply (v0.14.1 test run): a list of preferences, then a closing line.
    "Could you let me know your preferences? For example: Preferred destination type, coastal, mountain, urban, "
    "cultural, nature-based? Travel style, relaxing, active, family-friendly, solo, romantic? Any specific interests, "
    "food, hiking, history, art, beaches? This will help me suggest a well-matched option.",
]
PLAIN = [
    "I couldn't find an app named 'LinkedIn'. Would you like me to try opening it as a browser tab instead?",
    "I can check your reminders for you. What would you like me to do?",
    "Is there anything I can help you with regarding your schedule, files, or current projects?",
    "Is there anything specific about those topics you would like me to search for or look into further?",
    "I'm about to add a reminder: Connect with UTS. Should I go ahead? Please say yes or no.",
    "Done, it's in Reminders for 7 tonight.",
    "Jetstar has the cheapest at $89, leaving 6:05 am. Virgin is $129 at 7 am.",
    "How are you feeling about the interview?",
    # A yes/no offer after a list is not a choice between the list's items (v0.14.1 test run).
    "1. Telstra 5G plan: $45 a month.\n2. Optus 5G plan: $40.\n3. Vodafone 5G plan: $23.\nWould you like me to open "
    "Finder so you can compare them directly?",
    "Here's the table:\n```table\n| Plan | Price |\n| A or B | $10 |\n```",
]


def main() -> int:
    bad = [s for s in ASKS if not asks_choice_in_speech(s)] + [s for s in PLAIN if asks_choice_in_speech(s)]
    for s in bad:
        print("FAIL", "should ask" if s in ASKS else "should stay plain", repr(s[:100]))
    spec = next(t for t in TOOLS if t["function"]["name"] == "ask_choice")["function"]
    checks = {"guide says when to ask": "ASKING:" in TOOL_GUIDE and "recommended" in TOOL_GUIDE,
              "guide says when not to ask": "Don't ask when the request is clear" in TOOL_GUIDE,
              "tool asks for a recommendation": "recommended" in spec["parameters"]["properties"]
                                                and "Always set recommended" in spec["description"]}
    for k, ok in checks.items():
        if not ok:
            print("FAIL", k)
    n = len(ASKS) + len(PLAIN) + len(checks)
    fails = len(bad) + sum(not v for v in checks.values())
    print(f"{n - fails}/{n} passed")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
