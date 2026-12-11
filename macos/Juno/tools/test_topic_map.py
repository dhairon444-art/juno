"""Offline checks for server/topic_map.py: parsing, style picking, Mermaid output and the note section. No model."""
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "server"))
from topic_map import TopicMap, replace_note_section, small_talk  # noqa: E402

TURNS = [
    ("I want to plan two weeks in Japan in April.",
     'C root "Japan in April"\nN when "When to go" < root\nN stay "Where to stay" < root\nN budget "Budget" < root\nS explore\nEND'),
    ("When do the cherry blossoms peak?",
     'C when "When to go" < root\nC bloom "Blossom peak" < when\nW bloom "Week 1"\nN crowds "Crowds" < when\nN golden "Golden Week" < when\nEND'),
    ("Should I base myself in Tokyo or Kyoto?",
     'C stay "Where to stay" < root\nC tvk "Tokyo or Kyoto" < stay\nQ tvk "Tokyo or Kyoto?"\nV Tokyo | Feel | Big city, nightlife\nV Kyoto | Feel | Temples, slower\nV Tokyo | Hotels | Most choice\nV Kyoto | Hotels | Books up early\nS compare\nEND'),
    ("Is the JR pass worth it?",
     'C jr "JR pass" < root\nQ jr "JR pass worth it?"\nC jryes "Only for long trips" < jr\nN suica "Suica card" < jr\nW jr "Before you go"\nS decide\nEND'),
    ("Thanks!", "END"),
    ("Let's split it: week one Tokyo, week two Kyoto.",
     'C plan "Itinerary" < root\nC w1 "Week 1 Tokyo" < plan\nW w1 "Week 1"\nC w2 "Week 2 Kyoto" < plan\nW w2 "Week 2"\nN nara "Nara day trip" < plan\nW nara "Week 2"\nS plan\nEND'),
]


def main() -> int:
    tm = TopicMap()
    for user, out in TURNS:
        if small_talk(user):
            continue
        tm.apply(out, user)
        print(f"turn {tm.turn}: auto={tm.auto} reason={tm.reason!r}")
    assert tm.nodes["root"]["l"] == "Japan in April"
    assert tm.status(tm.nodes["w1"]) == "cur" and tm.status(tm.nodes["nara"]) == "sug"
    assert tm.auto == "plan", tm.auto
    ev = tm.event()
    out_dir = Path(sys.argv[1]) if len(sys.argv) > 1 else None
    for s, src in ev["maps"].items():
        assert src, s
        print(f"--- {s}\n{src}")
    if out_dir:
        out_dir.mkdir(parents=True, exist_ok=True)
        (out_dir / "maps.json").write_text(json.dumps(ev["maps"]))
    note = replace_note_section("# x\n\n## Transcript\n\nhi\n", tm.note_section())
    assert "## Topic map" in note and note.index("## Topic map") < note.index("## Transcript")
    again = replace_note_section(note, tm.note_section())
    assert again.count("## Topic map") == 1
    back = TopicMap.from_note(note)
    assert back and back.turn == tm.turn and back.nodes.keys() == tm.nodes.keys()
    # junk never breaks the map
    tm.apply("Sure! Here is the map:\n```\nC 12 bad\nN x \"\" < y\nEND", "ok then")
    tm.set_style("compare"); assert tm.style() == "compare"; tm.set_style("auto"); assert tm.style() == tm.auto
    print("--- note\n" + tm.note_section()[:600])
    print("OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
