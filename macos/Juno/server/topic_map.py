"""v0.12 topic map: the talk as a live Mermaid map (owner's pick B, 11 Dec 2026).

After each reply has been spoken, the talker reads the current topic list and the latest turn and writes a few
short lines of changes (never a whole diagram). That runs as an idle job on the GPU thread, in small steps,
only while Juno is quiet and you are not speaking, so it never delays a reply. The diagram itself is drawn
from the topic list by plain functions, one per style, so switching style costs no model time.

Line format the talker writes (anything else is ignored):
    S explore|trail|decide|plan|compare      the shape of the talk now (a hint; rules have the last word)
    C id "label" < parent                    talked about (new or existing topic)
    N id "label" < parent                    worth exploring next, not talked about yet
    Q id "question?"                         this topic is a choice or yes/no question
    W id "phase"                             this topic belongs to a time or phase ("Week 1", "Before you go")
    V option | point | value                 a comparison cell
    END
"""
from __future__ import annotations

import json
import re
import time

STYLES = ("explore", "trail", "decide", "plan", "compare")
STYLE_NAMES = {"explore": "Explore", "trail": "Trail", "decide": "Decide", "plan": "Plan", "compare": "Compare"}
MAX_NODES = 48
MAX_NEW_SUGGESTIONS = 3
STALE_TURNS = 4          # suggestions skipped for this many turns leave the map

PROMPT = (
    "You keep a topic map of a spoken conversation between a user and an assistant. Read the current map and the "
    "latest turn, then write only the CHANGES, one per line, at most 8 lines, then END.\n"
    "C id \"label\" < parent   a topic the assistant actually talked about in this turn\n"
    "N id \"label\" < parent   a natural next topic NOT talked about yet (at most 3)\n"
    "Q id \"question?\"        the topic is a choice or yes/no question\n"
    "W id \"phase\"            the topic belongs to a time or phase, e.g. Week 1, Before you go\n"
    "V option | point | value  one cell of a comparison between options\n"
    "S style                   explore (learning about a subject), decide (a choice, should I, steps), "
    "plan (dates, weeks, order), compare (two or more options side by side) or trail (the talk jumps around)\n"
    "Rules: ids are one or two lowercase words joined by _. Labels are short noun phrases of 1 to 3 words, never "
    "sentences. Reuse existing ids instead of adding near copies. The main subject is id root; if the map is "
    "empty, start with C root \"subject\". The parent is the existing topic it belongs under. Use V only when "
    "options are weighed on the same points. Never invent what was not said. For small talk write only END.\n\n"
    "Example 1, empty map. User: I'm thinking of studying in Canada. Assistant: Good choice; you'll need a study "
    "permit, and the costs depend a lot on the province.\n"
    "C root \"Study in Canada\"\nC permit \"Study permit\" < root\nC costs \"Costs\" < root\n"
    "N province \"Choosing a province\" < root\nN work \"Working while studying\" < root\nS explore\nEND\n\n"
    "Example 2, same talk later. User: Toronto or Vancouver? Assistant: Toronto has more jobs; Vancouver is milder "
    "but rent is higher.\n"
    "C city \"Toronto or Vancouver\" < province\nQ city \"Toronto or Vancouver?\"\nV Toronto | Jobs | More jobs\n"
    "V Vancouver | Weather | Milder\nV Vancouver | Rent | Higher\nN rent \"Rent prices\" < costs\nS compare\nEND\n\n"
    "Example 3, same talk later. User: Let's do the first term in Toronto, then move. Assistant: Then book Toronto "
    "housing by July and look at Vancouver in spring.\n"
    "C term1 \"First term Toronto\" < city\nW term1 \"First term\"\nC housing \"Toronto housing\" < term1\n"
    "W housing \"By July\"\nN move \"Moving to Vancouver\" < city\nW move \"Spring\"\nS plan\nEND\n\n"
)

_LINE_CN = re.compile(r'^([CN])\s+([A-Za-z0-9_]{1,32})\s+"?([^"<|]{1,60}?)"?\s*(?:<\s*([A-Za-z0-9_]{1,32}))?\s*$')
_LINE_QW = re.compile(r'^([QW])\s+([A-Za-z0-9_]{1,32})\s+"?([^"<|]{1,60}?)"?\s*(?:<\s*[A-Za-z0-9_]{1,32})?\s*$')
_LINE_V = re.compile(r'^V\s+([^|]{1,40})\|([^|]{1,40})\|(.{1,60})$')
_LINE_S = re.compile(r'^S\s+(explore|trail|decide|plan|compare)\b', re.I)

_SMALL_TALK = re.compile(r"^\W*(hi|hey|hello|yo|thanks|thank you|cheers|ok(ay)?|cool|nice|great|awesome|bye|good (morning|"
                         r"afternoon|evening|night)|sure|yes|yeah|yep|no|nope|got it|i see|never ?mind|lol|haha|right)\W*$", re.I)
_R_COMPARE = re.compile(r"\b(compare|comparison|versus|vs\.?|or should i|which (is|one) (better|cheaper|best)|"
                        r"pros and cons|difference between|better than)\b|\b\w+ or \w+\?", re.I)
_R_DECIDE = re.compile(r"\b(should i|is it worth|worth it|do i need|decide|decision|whether|how (do|can) i|steps?|"
                       r"process|what happens if|go ahead)\b", re.I)
_R_PLAN = re.compile(r"\b(plan|schedule|itinerary|timeline|week \w+|weeks?|days?|months?|tomorrow|next (week|month)|"
                     r"first\b.*\bthen|deadline|by (monday|tuesday|wednesday|thursday|friday|saturday|sunday)|"
                     r"january|february|march|april|may|june|july|august|september|october|november|december|history)\b", re.I)
_REASON = {"explore": "exploring a subject", "trail": "the talk moves between subjects", "decide": "a choice or a question",
           "plan": "times and phases in order", "compare": "options side by side"}


def small_talk(text: str) -> bool:
    t = (text or "").strip()
    return not t or bool(_SMALL_TALK.match(t)) or len(re.findall(r"\w+", t)) <= 2


def _clean_label(s: str) -> str:
    s = re.sub(r"[\[\]{}()<>\"`|#;:]", " ", s or "")
    s = re.sub(r"\s+", " ", s).strip()
    words = s.split(" ")
    if len(words) > 5:
        s = " ".join(words[:5]) + "…"
    return s[:44]


def _q(s: str) -> str:
    return '"' + _clean_label(s).replace('"', "'") + '"'


class TopicMap:
    """One talk's topics. Not thread safe on its own: changed on the GPU thread, read by the event sender."""

    def __init__(self) -> None:
        self.nodes: dict[str, dict] = {}      # id -> {l, p, sug, cov, q, w}
        self.order: list[str] = []            # ids in the order they appeared
        self.turn_topic: dict[int, str] = {}  # turn -> the main topic of that turn
        self.cells: list[dict] = []           # comparison cells {o, k, v, turn}
        self.turn = 0
        self.auto = "explore"
        self.reason = "Auto: " + _REASON["explore"]
        self.pinned: str | None = None
        self._candidate: tuple[str, int] | None = None
        self.last_ms = 0.0

    # ---------------- state ----------------
    def empty(self) -> bool:
        return not self.nodes

    def style(self) -> str:
        return self.pinned or self.auto

    def status(self, n: dict) -> str:
        if n.get("cov"):
            return "cur" if n["cov"] == self.turn else "cov"
        return "sug"

    def visible(self, nid: str) -> bool:
        n = self.nodes[nid]
        return bool(n.get("cov")) or self.turn - n.get("sug", 0) < STALE_TURNS

    def children(self, nid: str) -> list[str]:
        return [k for k in self.order if self.nodes[k].get("p") == nid and self.visible(k)]

    def open_suggestions(self) -> list[str]:
        return sorted([k for k in self.order if not self.nodes[k].get("cov") and self.visible(k)],
                      key=lambda k: -self.nodes[k].get("sug", 0))

    def short_form(self, limit: int = 40) -> str:
        """The map as the talker reads it, in its own line format (C talked about, N still open)."""
        keep = [k for k in self.order if self.visible(k)]
        if len(keep) > limit:
            keep = keep[:4] + keep[-(limit - 4):]
        rows = []
        for k in keep:
            n = self.nodes[k]
            rows.append(f"{'C' if n.get('cov') else 'N'} {k} \"{n['l']}\"" + (f" < {n['p']}" if n.get("p") else ""))
            if n.get("w"):
                rows.append(f"W {k} \"{n['w']}\"")
        return "\n".join(rows) if rows else "(empty)"

    # ---------------- changes ----------------
    def apply(self, text: str, user: str = "") -> int:
        """Apply the talker's lines for a new turn. Returns how many lines were used."""
        self.turn += 1
        used, new_sug, hint, first_cov = 0, 0, None, None
        for raw in (text or "").splitlines():
            line = raw.strip().lstrip("-*• ").strip()
            if not line or line.upper() == "END":
                if line.upper() == "END":
                    break
                continue
            m = _LINE_CN.match(line)
            if m:
                kind, nid, label, parent = m.group(1), m.group(2).lower(), _clean_label(m.group(3)), (m.group(4) or "").lower()
                if not label:
                    continue
                if nid not in self.nodes:
                    if len(self.nodes) >= MAX_NODES or (kind == "N" and new_sug >= MAX_NEW_SUGGESTIONS):
                        continue
                    if not self.nodes and nid != "root":
                        # the first topic becomes the subject when the talker forgot root
                        self.nodes["root"] = {"l": label, "p": None, "sug": self.turn, "cov": self.turn}
                        self.order.append("root")
                        if nid == "root" or kind == "C":
                            first_cov = first_cov or "root"
                            used += 1
                            continue
                    p = parent if parent in self.nodes and parent != nid else ("root" if "root" in self.nodes and nid != "root" else None)
                    self.nodes[nid] = {"l": label, "p": p, "sug": self.turn}
                    self.order.append(nid)
                    if kind == "N":
                        new_sug += 1
                n = self.nodes[nid]
                if kind == "C":
                    if not n.get("cov"):
                        n["cov"] = self.turn
                    n["l"] = label or n["l"]
                    first_cov = first_cov or nid
                    up, hops = n.get("p"), 0
                    while up and up in self.nodes and hops < 6:   # talking about a part covers what it is part of
                        self.nodes[up].setdefault("cov", self.turn)
                        up, hops = self.nodes[up].get("p"), hops + 1
                used += 1
                continue
            m = _LINE_QW.match(line)
            if m and m.group(2).lower() in self.nodes:
                self.nodes[m.group(2).lower()]["q" if m.group(1) == "Q" else "w"] = _clean_label(m.group(3))[:40]
                used += 1
                continue
            m = _LINE_V.match(line)
            if m:
                o, k, v = (_clean_label(x) for x in m.groups())
                if o and k:
                    self.cells = [c for c in self.cells if not (c["o"] == o and c["k"] == k)]
                    self.cells.append({"o": o, "k": k, "v": v, "turn": self.turn})
                    used += 1
                continue
            m = _LINE_S.match(line)
            if m:
                hint = m.group(1).lower()
                used += 1
        if first_cov:
            self.turn_topic[self.turn] = first_cov
        self._pick_style(user, hint)
        return used

    def _pick_style(self, user: str, hint: str | None) -> None:
        """Auto changes style only on a clear change: the same new shape twice in a row, or once very clearly."""
        rule = None
        options = set(self._options())
        if _R_COMPARE.search(user or "") and len(options) >= 2:
            rule = "compare"
        elif _R_PLAN.search(user or "") and sum(1 for n in self.nodes.values() if n.get("w")) >= 2:
            rule = "plan"
        elif _R_DECIDE.search(user or "") or any(n.get("q") and n.get("cov") == self.turn for n in self.nodes.values()):
            rule = "decide"
        want = rule or hint or self.auto
        if want == "compare" and len(options) < 2:
            want = self.auto
        if want == "plan" and sum(1 for n in self.nodes.values() if n.get("w")) < 2:
            want = self.auto
        if want == self.auto:
            self._candidate = None
            if self.turn > 1 and not rule:
                self.reason = f"Auto: holding {STYLE_NAMES[self.auto]}"
            return
        clear = rule is not None   # the rules are strict; the talker's hint alone needs two turns in a row
        if clear or (self._candidate and self._candidate[0] == want and self._candidate[1] == self.turn - 1):
            self.auto, self._candidate = want, None
            self.reason = f"Auto: {STYLE_NAMES[want]}, {_REASON[want]}"
        else:
            self._candidate = (want, self.turn)

    def set_style(self, style: str | None) -> None:
        self.pinned = style if style in STYLES else None

    # ---------------- Mermaid ----------------
    def mermaid(self, style: str, narrow: bool = True) -> str | None:
        if self.empty():
            return None
        fn = {"explore": self._explore, "trail": self._trail, "decide": self._decide,
              "plan": self._plan_stack if narrow else self._plan, "compare": self._compare}[style]
        return fn()

    def _classes(self, out: list, cls: dict) -> None:
        for c, ids in cls.items():
            out.append(f"  classDef {c} stroke-width:1px")
            if ids:
                out.append(f"  class {','.join(ids)} {c}")

    def _explore(self) -> str:
        out = ["mindmap"]

        def walk(nid: str, depth: int) -> None:
            n = self.nodes[nid]
            pad = "  " * (depth + 1)
            out.append(pad + f"n_{nid}" + (f"(({_q(n['l'])}))" if depth == 0 else f"({_q(n['l'])})"))
            out.append(pad + "  :::" + self.status(n))
            for k in self.children(nid):
                if depth < 5:
                    walk(k, depth + 1)
        roots = [k for k in self.order if not self.nodes[k].get("p")]
        if len(roots) > 1:   # more than one subject: a plain centre
            out.append('  n__talk(("This talk"))')
            out.append("    :::cov")
            for r in roots:
                walk(r, 1)
        else:
            walk(roots[0], 0)
        return "\n".join(out)

    def _path(self) -> list[str]:
        path = []
        for t in sorted(self.turn_topic):
            k = self.turn_topic[t]
            if k in self.nodes and k not in path:
                path.append(k)
        return path or [self.order[0]]

    def _trail(self, direction: str = "TD") -> str:
        out, cls = [f"flowchart {direction}"], {"cov": [], "cur": [], "sug": []}
        path = self._path()
        for i, k in enumerate(path):
            out.append(f"  n_{k}[{_q(self.nodes[k]['l'])}]")
            cls[self.status(self.nodes[k])].append(f"n_{k}")
            if i:
                out.append(f"  n_{path[i - 1]} --> n_{k}")
        for k in self.open_suggestions():
            n = self.nodes[k]
            src = self.turn_topic.get(n.get("sug", 0)) or (n.get("p") if n.get("p") in path else path[-1])
            if src not in path:
                src = path[-1]
            out.append(f"  n_{k}({_q(n['l'])})")
            out.append(f"  n_{src} -.-> n_{k}")
            cls["sug"].append(f"n_{k}")
        self._classes(out, cls)
        return "\n".join(out)

    def _decide(self, direction: str = "TD") -> str:
        out, cls = [f"flowchart {direction}"], {"cov": [], "cur": [], "sug": []}
        path = self._path()
        drawn = set()
        for i, k in enumerate(path):
            n = self.nodes[k]
            out.append(f"  n_{k}" + (f"{{{_q(n['q'])}}}" if n.get("q") else f"[{_q(n['l'])}]"))
            cls[self.status(n)].append(f"n_{k}")
            drawn.add(k)
            if i:
                out.append(f"  n_{path[i - 1]} --> n_{k}")
            if n.get("q"):
                for c in self.children(k):
                    if c in path:
                        continue
                    cn = self.nodes[c]
                    out.append(f"  n_{c}[{_q(cn['l'])}]")
                    out.append(f"  n_{k} {'-.->' if self.status(cn) == 'sug' else '-->'} n_{c}")
                    cls[self.status(cn)].append(f"n_{c}")
                    drawn.add(c)
        last = path[-1]
        for k in self.open_suggestions():
            if k in drawn or self.nodes[k].get("sug") != self.turn:
                continue
            out.append(f"  n_{k}[{_q(self.nodes[k]['l'])}]")
            out.append(f"  n_{last} -.-> n_{k}")
            cls["sug"].append(f"n_{k}")
        self._classes(out, cls)
        return "\n".join(out)

    def _phases(self) -> list[tuple[str, list[str]]]:
        ph: dict[str, list[str]] = {}
        for k in self.order:
            n = self.nodes[k]
            if n.get("w") and self.visible(k):
                ph.setdefault(n["w"], []).append(k)
        rank = lambda w: 0 if re.match(r"(before|now|today|first|prep)", w, re.I) else (2 if re.match(r"(after|later|then|last)", w, re.I) else 1)
        return sorted(ph.items(), key=lambda kv: rank(kv[0]))   # stable: otherwise in the order they came up

    def _plan(self) -> str | None:
        ph = self._phases()
        if not ph:
            return None
        out = ["timeline"]
        for w, ids in ph:
            evs = [("○ " if self.status(self.nodes[k]) == "sug" else "● ") + _clean_label(self.nodes[k]["l"]) for k in ids]
            out.append(f"  {_clean_label(w)} : " + " : ".join(evs))
        return "\n".join(out)

    def _plan_stack(self) -> str | None:
        ph = self._phases()
        if not ph:
            return None
        out, cls = ["flowchart TD"], {"cov": [], "cur": [], "sug": []}
        for i, (w, ids) in enumerate(ph):
            out += [f"  subgraph P{i}[{_q(w)}]", "    direction LR"]
            for k in ids:
                out.append(f"    n_{k}[{_q(self.nodes[k]['l'])}]")
                cls[self.status(self.nodes[k])].append(f"n_{k}")
            out.append("  end")
            if i:
                out.append(f"  P{i - 1} --> P{i}")
        self._classes(out, cls)
        return "\n".join(out)

    def _options(self) -> list[str]:
        """The options being weighed: of the turns that compared two or more, the one whose options are real
        topics of the talk (Tokyo, Kyoto), the latest first; the talker sometimes uses V for plain lists."""
        labels = {n["l"].lower() for n in self.nodes.values()} | set(self.nodes)
        best, best_key = [], (-1, -1)
        for t in sorted({c["turn"] for c in self.cells}):
            opts = list(dict.fromkeys(c["o"] for c in self.cells if c["turn"] == t))
            if len(opts) < 2:
                continue
            known = sum(1 for o in opts if o.lower() in labels or o.lower().replace(" ", "_") in labels)
            key = (min(known, 2), t)
            if key >= best_key:
                best, best_key = opts[:4], key
        return best

    def _compare(self) -> str | None:
        opts = self._options()
        if len(opts) < 2:
            return None
        keys = list(dict.fromkeys(c["k"] for c in self.cells if c["o"] in opts))[:8]
        out = ["block-beta", f"  columns {len(opts) + 1}", "  space"]
        cls = {"cov": [], "cur": [], "gap": [], "head": [], "rowh": []}   # gap: not covered yet (not clickable)
        for i, o in enumerate(opts):
            out.append(f"  h{i}[{_q(o)}]")
            cls["head"].append(f"h{i}")
        for ri, k in enumerate(keys):
            out.append(f"  r{ri}[{_q(k)}]")
            cls["rowh"].append(f"r{ri}")
            for vi, o in enumerate(opts):
                c = next((c for c in self.cells if c["o"] == o and c["k"] == k), None)
                out.append(f"  c{ri}_{vi}[{_q(c['v'] if c and c['v'] else 'Not yet')}]")
                cls["gap" if not c or not c["v"] else ("cur" if c["turn"] == self.turn else "cov")].append(f"c{ri}_{vi}")
        self._classes(out, cls)
        return "\n".join(out)

    # ---------------- what the app and the note get ----------------
    def outline(self) -> list[dict]:
        rows = []

        def walk(nid: str, depth: int) -> None:
            n = self.nodes[nid]
            rows.append({"id": nid, "label": n["l"], "depth": depth, "status": self.status(n),
                         "turn": n.get("cov") or n.get("sug", 0)})
            for k in self.children(nid):
                walk(k, depth + 1)
        for r in [k for k in self.order if not self.nodes[k].get("p")]:
            walk(r, 0)
        return rows

    def event(self) -> dict:
        maps = {}
        for s in STYLES:
            try:
                maps[s] = self.mermaid(s, narrow=True)
            except Exception:
                maps[s] = None
        return {"t": "topicmap", "turn": self.turn, "auto": self.auto, "style": self.style(), "pinned": self.pinned,
                "reason": f"Pinned to {STYLE_NAMES[self.pinned]} for this talk" if self.pinned else self.reason,
                "maps": maps, "outline": self.outline(), "ms": round(self.last_ms)}

    def to_state(self) -> dict:
        return {"nodes": self.nodes, "order": self.order, "turn_topic": self.turn_topic, "cells": self.cells,
                "turn": self.turn, "auto": self.auto, "pinned": self.pinned}

    @classmethod
    def from_state(cls, d: dict) -> "TopicMap":
        tm = cls()
        try:
            tm.nodes = {str(k): dict(v) for k, v in (d.get("nodes") or {}).items()}
            tm.order = [k for k in d.get("order") or [] if k in tm.nodes]
            tm.turn_topic = {int(k): v for k, v in (d.get("turn_topic") or {}).items()}
            tm.cells = list(d.get("cells") or [])
            tm.turn = int(d.get("turn") or 0)
            tm.auto = d.get("auto") if d.get("auto") in STYLES else "explore"
            tm.pinned = d.get("pinned") if d.get("pinned") in STYLES else None
            tm.reason = "Auto: " + _REASON[tm.auto]
        except (TypeError, ValueError, AttributeError):
            return cls()
        return tm

    def note_section(self) -> str:
        """The map for the session note: Mermaid in the vault's bright style, the lists, and the state (hidden)."""
        if self.empty():
            return ""
        style = self.style()
        src = self.mermaid(style, narrow=False) or self.mermaid("explore", narrow=False) or ""
        if src.startswith(("flowchart", "block-beta")):
            src = re.sub(r"  classDef (cov|cur|sug|gap|head|rowh) stroke-width:1px", lambda m: "  classDef " + m.group(1) + " " + {
                "cov": "fill:#7dd3fc,stroke:#0c4a6e,color:#0b0b0d",
                "cur": "fill:#fde047,stroke:#713f12,color:#0b0b0d,stroke-width:2px",
                "sug": "fill:#ffffff,stroke:#9ca3af,color:#4b5563,stroke-dasharray:4 3",
                "gap": "fill:#ffffff,stroke:#9ca3af,color:#4b5563,stroke-dasharray:4 3",
                "head": "fill:#c4b5fd,stroke:#4c1d95,color:#0b0b0d",
                "rowh": "fill:#86efac,stroke:#14532d,color:#0b0b0d"}[m.group(1)], src)
        elif src.startswith("mindmap"):
            # Obsidian draws mindmap classes without the app's CSS: mark the suggestions in the label instead.
            lines = src.splitlines()
            for i, l in enumerate(lines):
                if l.strip() == ":::sug" and i > 0:
                    lines[i - 1] = re.sub(r'\("', '("○ ', lines[i - 1], count=1)
            src = "\n".join(l for l in lines if not l.strip().startswith(":::"))
        covered = [self.nodes[k]["l"] for k in self.order if self.nodes[k].get("cov")]
        open_ = [self.nodes[k]["l"] for k in self.open_suggestions()]
        state = json.dumps(self.to_state(), ensure_ascii=False, separators=(",", ":")).replace("%%", "% %")
        return "\n".join([
            "%% topic-map start %%",
            "## Topic map", "",
            f"Style: {STYLE_NAMES[style]}" + (" (picked by hand)" if self.pinned else " (picked by Juno)"), "",
            "```mermaid", src, "```", "",
            "**Talked about:** " + (", ".join(covered) or "nothing yet"), "",
            "**Still to explore:** " + (", ".join(open_) or "nothing open"), "",
            f"%% juno-topics {state} %%",
            "%% topic-map end %%", ""])

    @staticmethod
    def from_note(text: str) -> "TopicMap | None":
        m = re.search(r"%% juno-topics (\{.*?\}) %%", text or "")
        if not m:
            return None
        try:
            return TopicMap.from_state(json.loads(m.group(1)))
        except ValueError:
            return None


def replace_note_section(text: str, section: str) -> str:
    """Put the topic map section into a note: replace the old one, or insert it before the transcript."""
    if not section:
        return text
    start, end = "%% topic-map start %%", "%% topic-map end %%"
    i, j = text.find(start), text.find(end)
    if i >= 0 and j > i:
        return text[:i] + section.rstrip("\n") + text[j + len(end):]
    k = text.find("\n## Transcript")
    if k >= 0:
        return text[:k + 1] + section + "\n" + text[k + 1:]
    return text.rstrip("\n") + "\n\n" + section


class TopicJob:
    """The talker's update as small steps (a generator for the GPU thread's idle loop).

    Its own prompt cache holds the fixed instructions; each update processes only the map, the turn and the
    reply start. Every step does at most `chunk` prompt tokens or `burst` output tokens, and steps only run
    while `quiet()` says Juno is silent and you are not speaking."""

    def __init__(self, lm, tok, make_cache, trim_cache, can_trim) -> None:
        self.lm, self.tok = lm, tok
        self.make_cache, self.trim, self.can_trim = make_cache, trim_cache, can_trim
        self.cache = None
        self.prefix: list[int] = []
        self._fixed = 0

    def _render(self, body: str) -> list[int]:
        msgs = [{"role": "user", "content": PROMPT + body}]
        try:
            return list(self.tok.apply_chat_template(msgs, add_generation_prompt=True, tokenize=True, enable_thinking=False))
        except TypeError:
            return list(self.tok.apply_chat_template(msgs, add_generation_prompt=True, tokenize=True))

    def _offset(self) -> int | None:
        return next((c.offset for c in self.cache if hasattr(c, "offset")), None) if self.cache else None

    def steps(self, tm: TopicMap, turns: list[tuple[str, str]], quiet, alive, done, stats: dict,
              chunk: int = 32, burst: int = 2, max_tokens: int = 110):
        import mlx.core as mx
        from mlx_lm.generate import generate_step
        from mlx_lm.sample_utils import make_sampler
        while not quiet():
            if not alive():
                return
            yield
        user = " / ".join(u for u, _ in turns)[-500:]
        reply = " / ".join(r for _, r in turns)
        reply = re.sub(r"```.*?```", " ", reply, flags=re.S)
        reply = re.sub(r"\s+", " ", reply).strip()[:700]
        body = (f"Now the real talk. Current map:\n{tm.short_form()}\n\nLatest turn. User: {user} Assistant: {reply}\n\n"
                f"Changes for this turn only:")
        toks = self._render(body)
        busy = 0.0
        t_wall = time.perf_counter()
        # The fixed instructions stay cached; anything after them is trimmed off and read again.
        if not self._fixed:
            a, b = self._render("\u0001"), self._render("\u0002")
            while self._fixed < min(len(a), len(b)) and a[self._fixed] == b[self._fixed]:
                self._fixed += 1
        prefix = toks[:self._fixed]
        off = self._offset()
        if self.cache is None or prefix != self.prefix or not self.can_trim(self.cache):
            self.cache, self.prefix, off = self.make_cache(self.lm), prefix, 0
        elif off is not None and off > len(self.prefix):
            self.trim(self.cache, off - len(self.prefix))
        pos = len(self.prefix) if off else 0
        stats.update(prompt=len(toks) - pos, prefix=len(self.prefix), cached=bool(off))
        end = len(toks) - 1    # the last token goes to generate_step
        while pos < end:
            while not quiet():
                if not alive():
                    self.cache = None
                    return
                yield
            t0 = time.perf_counter()
            stop = min(end, pos + chunk)
            mx.eval(self.lm(mx.array([toks[pos:stop]]), cache=self.cache))
            pos = stop
            busy += time.perf_counter() - t0
            if pos < end:
                yield
        t0 = time.perf_counter()
        gen = generate_step(mx.array(toks[end:]), self.lm, prompt_cache=self.cache, max_tokens=max_tokens,
                            sampler=make_sampler(temp=0.0))
        eos = set(getattr(self.tok, "eos_token_ids", None) or [self.tok.eos_token_id])
        out_ids: list[int] = []
        text = ""
        n_out = 0
        try:
            while True:
                for _ in range(burst):
                    tok_, _ = next(gen)
                    tid = int(tok_.item() if hasattr(tok_, "item") else tok_)
                    n_out += 1
                    if tid in eos:
                        raise StopIteration
                    out_ids.append(tid)
                text = self.tok.decode(out_ids)
                if "END" in text:
                    break
                busy += time.perf_counter() - t0
                yield
                while not quiet():
                    if not alive():
                        self.cache = None
                        return
                    yield
                t0 = time.perf_counter()
        except StopIteration:
            pass
        busy += time.perf_counter() - t0
        text = self.tok.decode(out_ids)
        stats.update(out=n_out, busy_ms=busy * 1000, wall_ms=(time.perf_counter() - t_wall) * 1000, text=text)
        done(text)
