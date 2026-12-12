"""Offline checks for server/topic_map.py: parsing, style picking, Mermaid output and the note section. No model."""
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "server"))
from topic_map import MAP_SPLIT, SHOWN, TopicMap, key_figure, replace_note_section, rule_numbers, small_talk  # noqa: E402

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


EBIKE = [
    ("Is an e-bike worth it for my 9 km commute? I spend about $45 a week on the train.",
     "Probably yes on cost. $45 a week is about $2,340 a year, and servicing plus insurance runs about $350 a year, "
     "so a $2,500 bike pays for itself in about 15 months.",
     'C root "E-bike for the commute"\nC cost "Cost and payback" < root\nN motor "Hub or mid-drive" < root\n'
     'S decide\nD cost r "Train fares cost more than running a bike"\nEND'),
    ("There's a big hill near Royal Parade. Hub motor or mid-drive?",
     "A mid-drive climbs better because it works through the gears; a hub motor is cheaper and simpler. Compare a hub "
     "bike around $1,900 with a mid-drive around $3,200. In Victoria the limit is 250 W and 25 km/h.",
     'C motor "Hub or mid-drive" < root\nQ motor "Hub or mid-drive?"\nV Hub | Price | $1,900\n'
     'V Mid-drive | Price | $3,200\nD motor r "Mid-drive climbs better, uses the gears"\n'
     'D motor ? "Which one, after a test ride?"\nEND'),
]


def details_checks() -> None:
    nums = rule_numbers("Probably yes. $45 a week is about $2,340 a year, and a $2,500 bike pays back in about 15 months.\n"
                        "| Hub | $1,900 |\n1. First point")
    print("rule numbers:", nums)
    assert nums and "$45" in nums[0] and len(nums) <= 2 and not any("1,900" in n for n in nums), nums
    assert rule_numbers("Sure, happy to help with that.") == []
    assert key_figure("Hub bike around $1,900 with a mid-drive around $3,200") == "$1,900 vs $3,200"
    assert key_figure("Insurance runs about $150 to $250 a year") == "$150–$250 a year"
    tm = TopicMap()
    for user, reply, out in EBIKE:
        cut = out.index("\nD ")
        tm.apply(out[:cut], user, reply)      # topic lines first, as the engine does on the talker's first D line
        assert not any(d["k"] != "#" and d["turn"] == tm.turn for n in tm.nodes.values() for d in n.get("d", [])), \
            "only rule numbers until the D lines arrive"
        tm.extend(out[cut:])
    cost, motor = tm.nodes["cost"], tm.nodes["motor"]
    kinds = [d["k"] for d in motor["d"]]
    print("motor details:", motor["d"], "key:", tm.key("motor"))
    assert "r" in kinds and "?" in kinds and "#" in kinds, kinds
    assert tm.details("motor")[0]["k"] == "?"      # open questions first
    assert any(d["k"] == "#" for d in cost["d"]) and tm.key("cost")
    assert len([d for d in motor["d"] if d["k"] != "#"]) <= 3
    # a repeated detail is dropped
    n0 = len(motor["d"]); tm.extend('D motor r "Mid-drive climbs better using the gears"\nEND'); assert len(motor["d"]) == n0
    ev = tm.event()
    row = next(r for r in ev["outline"] if r["id"] == "motor")
    assert row["details"] and row["key"]
    assert "*" in ev["maps"]["explore"] and "`" in ev["maps"]["explore"], ev["maps"]["explore"]
    note = tm.note_section()
    assert "**Details:**" in note and "Hub or mid-drive" in note
    back = TopicMap.from_note(note)
    assert back.nodes["motor"]["d"] == motor["d"]
    print("--- e-bike explore\n" + ev["maps"]["explore"])


def news_checks() -> None:
    """The 11 Dec news talk's faults: a reused id moved a topic under the wrong parent, and a new id repeated a
    topic already on the map. Lines as the talker wrote them (server.log, turns 3, 4, 5 and 10)."""
    tm = TopicMap()
    tm.apply('C news "Today\'s news" < root\nC energy "Energy sector" < news\nEND')
    tm.apply('C energy "Energy sector history" < energy\nN renewables "Renewable growth" < energy\nN solar "Solar energy" < renewables\nEND')
    tm.apply('C growth "Renewable growth" < renewables\nN solar "Solar expansion" < growth\nEND')
    tm.apply('C cyber "Cyberattacks" < root\nC data "Personal data exposure" < cyber\nC warning "Government data warning" < data\nEND')
    tm.apply('C heatwave "Southeast heatwave" < root\nC warning "Heat warnings" < heatwave\nC bushfires "Bushfire risk" < heatwave\nEND')
    labels = [n["l"] for n in tm.nodes.values()]
    assert labels.count("Renewable growth") == 1, labels
    assert tm.nodes["warning"]["l"] == "Government data warning" and tm.nodes["warning"]["p"] == "data"
    heat = next(k for k, n in tm.nodes.items() if n["l"] == "Heat warnings")
    assert tm.nodes[heat]["p"] == "heatwave", tm.nodes[heat]
    assert tm.nodes["energy"]["l"] == "Energy sector history"      # same topic, new wording: relabelled in place
    print("news ok:", heat, tm.alias)


def subject_checks() -> None:
    """v0.13.1: an unrelated subject starts its own map (the talker's "< new", or the user moving on while the
    talker files it under the first subject); coming back to an earlier subject attaches to that map."""
    tm = TopicMap()
    for user, reply, out in EBIKE:
        tm.apply(out, user, reply)
    # 1. the talker says new
    tm.apply('C cook "Cooking tonight" < new\nC curry "Chickpea curry" < cook\nEND', "What should I cook tonight?")
    assert tm.subjects() == ["root", "cook"], tm.subjects()
    assert tm.subject_of("curry") == "cook"
    # 2. the talker files it under root, but the user moved on and it shares no words with the first subject
    tm.apply('C film "Weekend film" < root\nEND', "Different thing: any good films this weekend?")
    assert tm.subjects() == ["root", "cook", "film"], tm.subjects()
    # ... while a related topic under root stays where it is, even with a shift word
    tm.apply('C battery "E-bike battery range" < root\nEND', "Anyway, how far does an e-bike battery go?")
    assert tm.subject_of("battery") == "root"
    # 3. back to an earlier subject: "< new" with words of that subject attaches there
    tm.apply('C theft "Hub motor theft" < new\nEND', "Back to the bike: is a hub motor stolen more?")
    assert tm.subject_of("theft") == "root" and tm.nodes["theft"]["p"] == "motor", tm.nodes["theft"]
    tm.apply('C spice "Curry spices" < new\nEND', "What spices go in the curry?")
    assert tm.subject_of("spice") == "cook", tm.nodes["spice"]
    ev = tm.event()
    assert ev["subjects"] == 3 and set(ev["maps"]) == set(SHOWN), ev["maps"].keys()
    for st in ("explore", "decide"):
        parts = ev["maps"][st].split(MAP_SPLIT)
        assert len(parts) == 3 and all(p.startswith("%% map: ") for p in parts), (st, ev["maps"][st][:300])
        assert "n_cook" not in parts[0] and "n_cook" in parts[1] and "n_film" in parts[2]
    assert "This talk" not in ev["maps"]["explore"]
    note = tm.note_section()
    assert note.count("```mermaid") == 3 and "### Cooking tonight" in note, note[:800]
    back = TopicMap.from_note(note)
    assert back.subjects() == tm.subjects()
    # old notes: a pinned or picked Trail reads as Flow
    tm.set_style("trail"); assert tm.style() == "decide"
    print("subjects ok:", tm.subjects())
    print("--- explore, three maps\n" + ev["maps"]["explore"])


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
    assert "## Conversation map" in note and note.index("## Conversation map") < note.index("## Transcript")
    again = replace_note_section(note, tm.note_section())
    assert again.count("## Conversation map") == 1
    back = TopicMap.from_note(note)
    assert back and back.turn == tm.turn and back.nodes.keys() == tm.nodes.keys()
    # junk never breaks the map
    tm.apply("Sure! Here is the map:\n```\nC 12 bad\nN x \"\" < y\nEND", "ok then")
    tm.set_style("compare"); assert tm.style() == "compare"; tm.set_style("auto"); assert tm.style() == tm.auto
    print("--- note\n" + tm.note_section()[:600])
    details_checks()
    news_checks()
    subject_checks()
    print("OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
