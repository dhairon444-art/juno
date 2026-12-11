"""Checks for server/screen_text.py: tables and checklists in a voice reply go to the screen, not the voice,
and table/diagram/chart requests are spotted. Run: python3 macos/Juno/tools/test_screen_text.py"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "server"))
from screen_text import ScreenSplitter, format_note, wants_format  # noqa: E402

fails = 0


def check(name, got, want):
    global fails
    if got != want:
        fails += 1
        print(f"FAIL {name}\n  got:  {got!r}\n  want: {want!r}")


def run(text, step):
    """Stream text in pieces of `step` characters, like tokens."""
    sp = ScreenSplitter()
    said, shown = "", []
    for i in range(0, len(text), step):
        s, b = sp.feed(text[i:i + step])
        said += s
        shown += b
    s, b = sp.feed("", final=True)
    return said + s, shown + b


TABLE = "| Phone | Price |\n|---|---|\n| Pixel 10 | $999 |\n| iPhone 17 | $1,099 |"
cases = [
    ("table mid-reply", f"Here's the comparison.\n{TABLE}\nThe Pixel is cheaper.",
     "Here's the comparison.\nThe Pixel is cheaper.", [("table", TABLE)]),
    ("table first", f"{TABLE}\n\nPixel wins.", "\nPixel wins.", [("table", TABLE)]),
    ("table last, no newline", f"Sure.\n{TABLE}", "Sure.\n", [("table", TABLE)]),
    ("indented table", "Look:\n  | a | b |\n  |---|---|\n  | 1 | 2 |\nDone.", "Look:\nDone.",
     [("table", "| a | b |\n|---|---|\n| 1 | 2 |")]),
    ("fence untouched", "Here.\n```table\n| a |\n|---|\n```\nOk.", "Here.\n```table\n| a |\n|---|\n```\nOk.", []),
    ("checklist", "Plan:\n- [ ] Book flights\n- [x] Renew passport\nThat's it.", "Plan:\nThat's it.",
     [("markdown", "- [ ] Book flights\n- [x] Renew passport")]),
    ("links", "Sources:\n- [Apple](https://apple.com)\n- [Google](https://google.com)\n",
     "Sources:\n", [("links", "- [Apple](https://apple.com)\n- [Google](https://google.com)")]),
    ("plain bullets stay speech", "Two things:\n- one\n- two\n", "Two things:\n- one\n- two\n", []),
    ("inline pipe stays speech", "It's a | b, really.", "It's a | b, really.", []),
    ("dash sentence", "-5 degrees today.", "-5 degrees today.", []),
    ("table then checklist", f"{TABLE}\n- [ ] Buy it\n", "", [("table", TABLE), ("markdown", "- [ ] Buy it")]),
]
for name, text, said, shown in cases:
    for step in (1, 3, 7, 1000):
        got = run(text, step)
        check(f"{name} (step {step})", got, (said, shown))

def run_fences(text, step):
    sp = ScreenSplitter(take_fences=True)
    said, shown = "", []
    for i in range(0, len(text), step):
        s, b = sp.feed(text[i:i + step])
        said += s
        shown += b
    s, b = sp.feed("", final=True)
    return said + s, shown + b


for step in (1, 2, 5, 1000):
    check(f"take_fences (step {step})", run_fences("I've put it on screen.\n```table\n| a |\n|---|\n```\nDone.", step),
          ("I've put it on screen.\n\nDone.", [("fence", "table\n| a |\n|---|\n")]))
    check(f"take_fences unfinished (step {step})", run_fences("Here:\n```mermaid\nflowchart TD\nA-->B", step),
          ("Here:\n", [("fence", "mermaid\nflowchart TD\nA-->B")]))

FORMAT = [
    ("Can you present it in a tabular format in chat?", "table"),
    ("Put that in a table.", "table"),
    ("give me a quick comparison table of these phones", "table"),
    ("I want you to save all of these job roles in a tabular format", "table"),
    ("Compare them side by side", "table"),
    ("can use tabular format or use Mermic where needed", "table"),
    ("Draw a flowchart of the visa process", "diagram"),
    ("Show it as a mermaid diagram", "diagram"),
    ("make a timeline of my week", "diagram"),
    ("Can you make a bar chart of the prices?", "chart"),
    ("plot the numbers", "chart"),
    ("Make me a checklist for the move", "checklist"),
    ("give me a bulleted list", "list"),
    ("write me a python script that renames files", "code"),
    ("Can you book a table for two at 7?", None),
    ("What's on the table for tonight?", None),
    ("The table is wobbly.", None),
    ("Can you tell me the plot of Dune?", None),
    ("How are you today?", None),
]
for text, want in FORMAT:
    check(f"wants_format({text!r})", wants_format(text), want)

check("note voice says never read", "never read aloud" in format_note("table", chat=False), True)
from screen_text import has_format, says_shown  # noqa: E402
check("says_shown", [says_shown(x) for x in ["I've put a table on screen comparing the four planets.",
                                              "Here's a checklist to help with moving house.",
                                              "The capital of France is Paris."]], [True, True, False])
check("has_format", [has_format(x) for x in ["Sure:\n| a | b |\n|---|---|", "Steps:\n1. Boil\n2. Pour",
                                              "I've put a table on screen."]], [True, True, False])
check("note chat", "here in the chat" in format_note("table", chat=True), True)

print("screen_text: all good" if not fails else f"screen_text: {fails} failure(s)")
sys.exit(1 if fails else 0)
