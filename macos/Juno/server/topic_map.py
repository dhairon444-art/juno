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
    D id r|?|d|# "detail"                    v0.13: a reason, open question, decision or number under a topic
    END

v0.13 (owner's pick A, 12 Dec 2026): topics keep their finer points. Numbers (prices, percentages, distances, dates,
times) are taken from the reply by rule on the CPU, so the talker spends its few D lines on reasons, open questions
and decisions, written after its topic lines in the same idle pass. The topic lines are applied as soon as the
talker starts on its D lines, so the map lands as fast as before. Each map box shows one key figure.
Also fixed from the 11 Dec news talk: a reused id with a new label ("warning": a data warning, later "Heat
warnings") becomes a new topic under its own parent instead of relabelling the old one where it was, and a new id
whose label is already on the map ("Renewable growth" twice) is folded into the existing topic.
"""
from __future__ import annotations

import json
import re
import time

STYLES = ("explore", "trail", "decide", "plan", "compare")
# v0.13.1 (owner, 12 Dec 2026): four plainly named styles. Trail (topics in order) is folded into Flow (the same
# order, plus question diamonds), so "trail" is only read from older notes and treated as "decide".
SHOWN = ("explore", "decide", "plan", "compare")
STYLE_NAMES = {"explore": "Mind map", "trail": "Flow", "decide": "Flow", "plan": "Timeline", "compare": "Table"}
MAP_SPLIT = "\n%% next map %%\n"   # between the separate maps of one style (one per unrelated subject)
MAX_NODES = 48
MAX_NEW_SUGGESTIONS = 3
MAX_MODEL_DETAILS = 3    # D lines per turn
MAX_RULE_NUMBERS = 2     # numbers taken from the reply per turn
MAX_DETAILS = 10         # per topic (open questions are kept first)
STALE_TURNS = 4          # suggestions skipped for this many turns leave the map

PROMPT = (
    "You keep a topic map of a spoken conversation between a user and an assistant. Read the current map and the "
    "latest turn, then write only the CHANGES, one per line: topic lines first (at most 8), then at most 3 D lines, "
    "then END.\n"
    "C id \"label\" < parent   a topic the assistant actually talked about in this turn\n"
    "N id \"label\" < parent   a natural next topic NOT talked about yet (at most 3)\n"
    "Q id \"question?\"        the topic is a choice or yes/no question\n"
    "W id \"phase\"            the topic belongs to a time or phase, e.g. Week 1, Before you go\n"
    "V option | point | value  one cell of a comparison between options\n"
    "D id r \"reason\"         why: a reason or cause given for this topic, at most 8 words\n"
    "D id ? \"question?\"      a question left open about this topic\n"
    "D id d \"decision\"       something the user decided\n"
    "S style                   explore (learning about a subject), decide (a choice, should I, steps), "
    "plan (dates, weeks, order) or compare (two or more options side by side)\n"
    "Rules: ids are one or two lowercase words joined by _. Labels are short noun phrases of 1 to 3 words, never "
    "sentences. Reuse the existing id when the topic is already on the map; never reuse an id for a different "
    "topic. The first subject is id root; if the map is empty, start with C root \"subject\". The parent is the "
    "existing topic the new one is a part of, never just the last topic. When the talk turns to a subject that "
    "is unrelated to everything on the map, write < new: it starts its own separate map. When the talk comes "
    "back to an earlier subject, put it under that subject's topics. Use V only when options are weighed on the same points. Numbers are noted "
    "automatically, so D lines are for reasons, open questions and decisions. Never invent what was not said. "
    "For small talk write only END.\n\n"
    "Example 1, empty map. User: I'm thinking of studying in Canada. Assistant: Good choice; you'll need a study "
    "permit, and the costs depend a lot on the province.\n"
    "C root \"Study in Canada\"\nC permit \"Study permit\" < root\nC costs \"Costs\" < root\n"
    "N province \"Choosing a province\" < root\nN work \"Working while studying\" < root\nS explore\n"
    "D costs r \"Costs depend on the province\"\nEND\n\n"
    "Example 2, same talk later. User: Toronto or Vancouver? Assistant: Toronto has more jobs; Vancouver is milder "
    "but rent is higher.\n"
    "C city \"Toronto or Vancouver\" < province\nQ city \"Toronto or Vancouver?\"\nV Toronto | Jobs | More jobs\n"
    "V Vancouver | Weather | Milder\nV Vancouver | Rent | Higher\nN rent \"Rent prices\" < costs\nS compare\n"
    "D city ? \"Which city first?\"\nEND\n\n"
    "Example 3, same talk later. User: Let's do the first term in Toronto, then move. Assistant: Then book Toronto "
    "housing by July and look at Vancouver in spring.\n"
    "C term1 \"First term Toronto\" < city\nW term1 \"First term\"\nC housing \"Toronto housing\" < term1\n"
    "W housing \"By July\"\nN move \"Moving to Vancouver\" < city\nW move \"Spring\"\nS plan\n"
    "D term1 d \"First term in Toronto\"\nEND\n\n"
    "Example 4, same talk later, an unrelated subject. User: Different thing, how's the weather back home? "
    "Assistant: Sydney has a heat warning this week.\n"
    "C weather \"Sydney weather\" < new\nC heat \"Heat warning\" < weather\nEND\n\n"
    "Example 5, same talk later, back to the first subject. User: Is rent cheaper near campus in Toronto? "
    "Assistant: A little; shared flats are the cheapest.\n"
    "C rent \"Rent prices\" < costs\nD rent r \"Shared flats are cheapest\"\nEND\n\n"
)

_LINE_CN = re.compile(r'^([CN])\s+([A-Za-z0-9_]{1,32})\s+"?([^"<|]{1,60}?)"?\s*(?:<\s*([A-Za-z0-9_]{1,32}))?\s*$')
_LINE_QW = re.compile(r'^([QW])\s+([A-Za-z0-9_]{1,32})\s+"?([^"<|]{1,60}?)"?\s*(?:<\s*[A-Za-z0-9_]{1,32})?\s*$')
_LINE_V = re.compile(r'^V\s+([^|]{1,40})\|([^|]{1,40})\|(.{1,60})$')
_LINE_S = re.compile(r'^S\s+(explore|trail|decide|plan|compare)\b', re.I)
_LINE_D = re.compile(r'^D\s+([A-Za-z0-9_]{1,32})\s+(r|why|\?|q|d|ok|✓|#|n)\s+"?([^"<|]{2,80}?)"?\s*$', re.I)
_KIND = {"r": "r", "why": "r", "?": "?", "q": "?", "d": "d", "ok": "d", "✓": "d", "#": "#", "n": "#"}

# Numbers by rule: money, percentages, measures, times and dates in the reply (no model time).
_MONTHS = r"(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|june?|july?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)"
_NUM = re.compile(
    r"(?:[$€£¥]|\b(?:A|US|NZ|C)\$)\s?\d[\d,]*(?:\.\d+)?(?:\s?(?:k|m|bn|million|billion|trillion)\b)?"
    r"|\b\d[\d,]*(?:\.\d+)?\s?(?:%|percent\b|per cent\b)"
    r"|\b\d[\d,]*(?:\.\d+)?\s?(?:km/h|mph|km|kms|kilometres?|kilometers?|miles?|m|cm|mm|kg|g|lbs?|kwh|kw|w|watts?|"
    r"°\s?c|°\s?f|degrees?|c|l|litres?|liters?|gb|tb|mb|hours?|hrs?|minutes?|mins?|seconds?|days?|weeks?|months?|years?|"
    r"people|points?)\b"
    r"|\b\d{1,2}(?::\d{2})?\s?(?:am|pm)\b|\b\d{1,2}:\d{2}\b"
    r"|\b\d{1,2}(?:st|nd|rd|th)?\s" + _MONTHS + r"\b(?:\s\d{4})?|\b" + _MONTHS + r"\s\d{1,2}(?:st|nd|rd|th)?\b", re.I)
_CLAUSE = re.compile(r"(?<=[.;!?])\s+|\s+[—–]\s+|,\s+(?!\d)|\s*\(|\)\s*|:\s+")

_SMALL_TALK = re.compile(r"^\W*(hi|hey|hello|yo|thanks|thank you|cheers|ok(ay)?|cool|nice|great|awesome|bye|good (morning|"
                         r"afternoon|evening|night)|sure|yes|yeah|yep|no|nope|got it|i see|never ?mind|lol|haha|right)\W*$", re.I)
_R_COMPARE = re.compile(r"\b(compare|comparison|versus|vs\.?|or should i|which (is|one) (better|cheaper|best)|"
                        r"pros and cons|difference between|better than)\b|\b\w+ or \w+\?", re.I)
_R_DECIDE = re.compile(r"\b(should i|is it worth|worth it|do i need|decide|decision|whether|how (do|can) i|steps?|"
                       r"process|what happens if|go ahead)\b", re.I)
_R_PLAN = re.compile(r"\b(plan|schedule|itinerary|timeline|week \w+|weeks?|days?|months?|tomorrow|next (week|month)|"
                     r"first\b.*\bthen|deadline|by (monday|tuesday|wednesday|thursday|friday|saturday|sunday)|"
                     r"january|february|march|april|may|june|july|august|september|october|november|december|history)\b", re.I)
_SHIFT = re.compile(r"\b(different (thing|topic|question|subject)|something (else|different)|unrelated|change (of )?(the )?"
                    r"subject|new (topic|subject|question)|on another note|switching gears|totally different|random "
                    r"question|by the way|anyway|moving on)\b", re.I)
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


def _qk(label: str, key: str) -> str:
    """A box label with its key figure as a second, italic line (a Mermaid markdown string)."""
    if not key:
        return _q(label)
    lab = _clean_label(label).replace('"', "'").replace("*", "")
    k = re.sub(r"[\"`*_\[\]{}<>|#;]", " ", key).strip()
    return '"`' + lab + "\n*" + k + '*`"'


def _norm_words(s: str) -> list[str]:
    ws = re.sub(r"[^a-z0-9 ]", " ", (s or "").lower()).split()
    return [w[:-1] if len(w) > 3 and w.endswith("s") and not w.endswith("ss") else w for w in ws]


def similar_detail(a: str, b: str) -> bool:
    """The near-copy check used for profile facts (memory._similar): most words of the shorter one are in the other."""
    na, nb = set(_norm_words(a)), set(_norm_words(b))
    if not na or not nb:
        return False
    return len(na & nb) / min(len(na), len(nb)) >= 0.8


_STOP = {"a", "an", "the", "of", "in", "on", "and", "for", "to", "with", "at", "by"}
_COMMON = set("i me my you your it its is are was be do does did can could should would will what which who how why "
              "when where this that these those there here about back more less some any just so but or not no yes "
              "get go going thing things like want need know think tell say said also than then now really very "
              "good best better much many one two".split())


def same_topic(a: str, b: str) -> bool:
    """Two topic labels for the same thing: nearly every word shared, counted against the longer label (so
    "Costs" and "Rent costs" stay two topics, while "Renewable growth" twice is one)."""
    na, nb = set(_norm_words(a)) - _STOP, set(_norm_words(b)) - _STOP
    if not na or not nb:
        return False
    return len(na & nb) / max(len(na), len(nb)) >= 0.8


def _clean_detail(s: str, words: int = 9) -> str:
    s = re.sub(r"[\[\]{}<>\"`|#*_~]", " ", s or "")
    s = re.sub(r"\s+", " ", s).strip(" ,.;:-")
    ws = s.split(" ")
    if len(ws) > words:
        s = " ".join(ws[:words]) + "…"
    return (s[:1].upper() + s[1:])[:72]


def _num_keys(text: str) -> set[str]:
    return {re.sub(r"[\s,]", "", m.group(0).lower()) for m in _NUM.finditer(text or "")}


def rule_numbers(reply: str, limit: int = MAX_RULE_NUMBERS, seen: set[str] | None = None) -> list[str]:
    return [p for p, _ in rule_numbers_ctx(reply, limit, seen)]


def rule_numbers_ctx(reply: str, limit: int = MAX_RULE_NUMBERS, seen: set[str] | None = None) -> list[tuple[str, str]]:
    """Short phrases around the numbers in a reply (prices, percentages, measures, dates, times), by pattern.
    Returns (phrase, the sentence it came from). Tables, code, list numbering and questions are skipped, and so are numbers already noted (`seen`, such as
    the user's own "9 km" said back in every reply); each phrase is the clause the number is in, cut to 10
    words around it."""
    seen = set(seen or ())
    text = re.sub(r"```.*?```", " ", reply or "", flags=re.S)
    text = "\n".join(l for l in text.splitlines() if not l.lstrip().startswith("|"))
    text = re.sub(r"^\s*(?:\d+[.)]|[-*•])\s+", "", text, flags=re.M)
    text = re.sub(r"[*_`#>]+", "", text)
    out: list[str] = []
    found: list[tuple[str, str]] = []
    clauses = [(c, sent) for sent in re.split(r"(?<=[.!?])\s+|\n+", text) if not sent.rstrip().endswith("?")
               for c in _CLAUSE.split(sent)]   # Juno asking back ("Does it last a 9 km trip?") is not a fact
    for clause, sent in clauses:
        clause = re.sub(r"^(?:and|but|so|which|while|or|then)\s+", "", (clause or "").strip(), flags=re.I)
        m = _NUM.search(clause)
        if not m or not (_num_keys(clause) - seen):
            continue
        ws = clause.split()
        if len(ws) > 10:
            # the words around the first number: 3 before, 6 after
            before = len(clause[:m.start()].split())
            lo = max(0, before - 3)
            ws = ws[lo:lo + 10]
        phrase = _clean_detail(" ".join(ws), 10)
        if len(phrase) < 4 or any(similar_detail(phrase, o) for o in out):
            continue
        out.append(phrase)
        found.append((phrase, sent))
        seen |= _num_keys(phrase)
        if len(out) >= limit:
            break
    return found


def key_figure(text: str) -> str:
    """One short figure for a map box: the detail itself when short, else its numbers ("$1,900 vs $3,200")."""
    t = re.sub(r"[`*\"]", "", text or "").strip()
    ms = list(_NUM.finditer(t))
    if not ms:
        return t if len(t) <= 24 else t[:23].rstrip() + "…"
    gap = t[ms[0].end():ms[1].start()] if len(ms) > 1 else ""
    if len(ms) > 1 and re.fullmatch(r"\s*(?:to|-|–)\s*", gap):   # a range: "$150 to $250 a year" -> "$150–$250"
        k = ms[0].group(0).strip() + "–" + ms[1].group(0).strip()
        rate = re.match(r"\s+(?:a|an|per|each)\s+\w+", t[ms[1].end():])
        if rate and len(k + rate.group(0)) <= 24:
            k += rate.group(0)
        if len(k) <= 24:
            return k
    if len(ms) > 1 and re.search(r"\b(vs\.?|versus|with|against|compared|or|while)\b", gap, re.I):
        k = ms[0].group(0).strip() + " vs " + ms[1].group(0).strip()   # two options side by side
        if len(k) <= 24:
            return k
    k = ms[0].group(0).strip()
    rate = re.match(r"\s+(?:a|an|per|each)\s+\w+|/\w+", t[ms[0].end():])   # "$45 a week", "$45/week"
    if rate and len(k + rate.group(0)) <= 24:
        k += rate.group(0)
    return k[:24]


class TopicMap:
    """One talk's topics. Not thread safe on its own: changed on the GPU thread, read by the event sender."""

    def __init__(self) -> None:
        self.nodes: dict[str, dict] = {}      # id -> {l, p, sug, cov, q, w, d: [{k, t, turn}]}
        self.order: list[str] = []            # ids in the order they appeared
        self.turn_topic: dict[int, str] = {}  # turn -> the main topic of that turn
        self.cells: list[dict] = []           # comparison cells {o, k, v, turn}
        self.alias: dict[str, str] = {}       # ids the talker used for a topic already on the map
        self.said: set[str] = set()           # numbers the user has said this talk (not new when Juno says them back)
        self._ctx: dict = {}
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
            if n.get("d") and self.turn - (n.get("cov") or 0) < 3:
                for d in [d for d in n["d"] if d["k"] != "#"][-2:]:   # numbers are kept by rule; not worth tokens
                    rows.append(f"D {k} {d['k']} \"{d['t']}\"")
        return "\n".join(rows) if rows else "(empty)"

    # ---------------- changes ----------------
    def apply(self, text: str, user: str = "", reply: str = "") -> int:
        """Apply the talker's lines for a new turn (and the numbers in the reply, by rule). Returns how many
        lines were used. More lines for the same turn (its D lines) can follow with extend()."""
        self.turn += 1
        self._ctx = {"turn": self.turn, "user": user, "new_sug": 0, "hint": None, "first_cov": None, "remap": {},
                     "model_d": 0, "styled": False, "covs": []}
        used = self._lines(text)
        ctx = self._ctx
        if ctx["first_cov"]:
            self.turn_topic[self.turn] = ctx["first_cov"]
        self._pick_style(user, ctx["hint"])
        ctx["styled"] = True
        # Numbers go to this turn's topic whose label best matches the sentence the number was said in (the
        # first one on a tie, the subject only when nothing else was covered), and only when the reply mentions one of this turn's topics at all: an
        # update that covers two turns can leave the newest turn's subject off the map.
        self.said |= _num_keys(user)
        covs = [k for k in dict.fromkeys(ctx["covs"]) if k in self.nodes]
        words = {k: set(_norm_words(self.nodes[k]["l"])) - _STOP for k in covs}
        said_words = set(_norm_words(reply))
        if covs and any(words[k] & said_words for k in covs):
            seen = {k for n in self.nodes.values() for d in n.get("d") or [] for k in _num_keys(d["t"])} | self.said
            cand = [k for k in covs if k != "root"] or covs   # the subject only when nothing else was covered
            for phrase, sent in rule_numbers_ctx(reply, seen=seen):
                sw = set(_norm_words(sent))
                best = max(cand, key=lambda k: (len(words[k] & sw), -cand.index(k)))
                self._add_detail(best, "#", phrase)
        return used

    def extend(self, text: str) -> int:
        """More lines for the turn apply() started: the talker's D lines, which arrive after its topic lines."""
        ctx = getattr(self, "_ctx", None)
        if not ctx or ctx["turn"] != self.turn:
            return 0
        had = ctx["first_cov"]
        used = self._lines(text)
        if ctx["first_cov"] and not had:
            self.turn_topic[self.turn] = ctx["first_cov"]
        return used

    # ---------------- subjects (v0.13.1) ----------------
    def subject_of(self, nid: str) -> str:
        hops = 0
        while self.nodes.get(nid, {}).get("p") and hops < 16:
            nid, hops = self.nodes[nid]["p"], hops + 1
        return nid

    def subjects(self) -> list[str]:
        """The separate maps: one per unrelated subject, in the order they came up."""
        return [k for k in self.order if not self.nodes[k].get("p")]

    def _words(self, nid: str) -> set[str]:
        n = self.nodes[nid]
        text = n["l"] + " " + nid.replace("_", " ") + " " + " ".join(d["t"] for d in n.get("d") or [])
        return set(_norm_words(text)) - _STOP

    def _related(self, label: str, within: str | None = None, user: str = "") -> str | None:
        """The topic a new label belongs under, judged by the words it shares with each subject's topics, ids
        and details: half the label's words, or two content words of what the user said. None when it is
        unrelated to every subject on the map."""
        lw = set(_norm_words(label)) - _STOP
        uw = set(_norm_words(user)) - _STOP - _COMMON
        if not lw:
            return None
        best, best_key = None, (0, 0)
        for sid in ([within] if within else self.subjects()):
            members = [k for k in self.order if self.subject_of(k) == sid]
            tree = set().union(*(self._words(k) for k in members)) if members else set()
            if len(lw & tree) * 2 < len(lw) and len(uw & tree) < 2:
                continue
            # under the topic that shares the most words (a subject's own centre on a tie)
            node = max(members, key=lambda k: (len(lw & self._words(k)), len(uw & self._words(k)), k == sid))
            key = (len(lw & tree) + len(uw & tree), len(lw & self._words(node)))
            if key > best_key:
                best, best_key = node, key
        return best

    def _resolve(self, nid: str) -> str:
        nid = self._ctx["remap"].get(nid, nid)
        hops = 0
        while nid in self.alias and hops < 4:
            nid, hops = self.alias[nid], hops + 1
        return nid

    def _same_label_node(self, label: str, skip: str = "") -> str | None:
        for k in self.order:
            if k != skip and same_topic(self.nodes[k]["l"], label):
                return k
        return None

    def _lines(self, text: str) -> int:
        ctx = self._ctx
        used = 0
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
                nid, parent = self._resolve(nid), self._resolve(parent) if parent else ""
                if nid in self.nodes and nid != "root" and parent and parent in self.nodes \
                        and parent != self.nodes[nid].get("p") and parent != nid \
                        and not similar_detail(self.nodes[nid]["l"], label):
                    # The talker reused an id for a different topic (11 Dec: "warning" was a data warning, then
                    # "Heat warnings" under the heatwave). Keep the old topic where it is; this is a new one.
                    fresh, i = f"{nid}_2", 2
                    while fresh in self.nodes:
                        i += 1
                        fresh = f"{nid}_{i}"
                    ctx["remap"][m.group(2).lower()] = fresh
                    nid = fresh
                if nid not in self.nodes:
                    same = self._same_label_node(label)
                    if same:
                        # A new id for a topic already on the map ("Renewable growth" twice): the same topic.
                        self.alias[nid] = same
                        ctx["remap"][m.group(2).lower()] = same
                        nid = same
                if nid not in self.nodes:
                    if len(self.nodes) >= MAX_NODES or (kind == "N" and ctx["new_sug"] >= MAX_NEW_SUGGESTIONS):
                        continue
                    if not self.nodes and nid != "root":
                        # the first topic becomes the subject when the talker forgot root
                        self.nodes["root"] = {"l": label, "p": None, "sug": self.turn, "cov": self.turn}
                        self.order.append("root")
                        if nid == "root" or kind == "C":
                            self.alias[nid] = "root"
                            ctx["first_cov"] = ctx["first_cov"] or "root"
                            used += 1
                            continue
                    p = parent if parent in self.nodes and parent != nid else ("root" if "root" in self.nodes and nid != "root" else None)
                    if parent == "new":
                        # the talker calls it a new subject: a separate map, unless its words tie it to a subject
                        # already on the map (coming back to an earlier subject)
                        p = self._related(label, user=ctx["user"] or "")
                    elif p and not self.nodes[p].get("p") and _SHIFT.search(ctx["user"] or "") \
                            and not self._related(label, within=p, user=ctx["user"] or ""):
                        # put under a subject's centre while the user says the talk moves on, and sharing no
                        # words with that subject: a separate map (or the earlier subject it does relate to)
                        p = self._related(label)
                    self.nodes[nid] = {"l": label, "p": p, "sug": self.turn}
                    self.order.append(nid)
                    if kind == "N":
                        ctx["new_sug"] += 1
                n = self.nodes[nid]
                if kind == "C":
                    if not n.get("cov"):
                        n["cov"] = self.turn
                    n["l"] = label or n["l"]
                    ctx["first_cov"] = ctx["first_cov"] or nid
                    ctx["covs"].append(nid)
                    up, hops = n.get("p"), 0
                    while up and up in self.nodes and hops < 6:   # talking about a part covers what it is part of
                        self.nodes[up].setdefault("cov", self.turn)
                        up, hops = self.nodes[up].get("p"), hops + 1
                used += 1
                continue
            m = _LINE_QW.match(line)
            if m and self._resolve(m.group(2).lower()) in self.nodes:
                self.nodes[self._resolve(m.group(2).lower())]["q" if m.group(1) == "Q" else "w"] = _clean_label(m.group(3))[:40]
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
            m = _LINE_D.match(line)
            if m:
                nid = self._resolve(m.group(1).lower())
                if nid not in self.nodes:
                    nid = next((k for k in ctx["covs"] if k != "root"), ctx["first_cov"] or "")
                if nid in self.nodes and ctx["model_d"] < MAX_MODEL_DETAILS:
                    if self._add_detail(nid, _KIND[m.group(2).lower()], m.group(3)):
                        ctx["model_d"] += 1
                        used += 1
                continue
            m = _LINE_S.match(line)
            if m:
                ctx["hint"] = m.group(1).lower()
                used += 1
        return used

    def _add_detail(self, nid: str, kind: str, text: str) -> bool:
        t = _clean_detail(text, 8 if kind != "#" else 10)
        if kind == "?" and not t.endswith("?"):
            t = t.rstrip("…") + "?"
        if len(t) < 3:
            return False
        ds = self.nodes[nid].setdefault("d", [])
        if any(similar_detail(d["t"], t) for d in ds):
            return False
        ds.append({"k": kind, "t": t, "turn": self.turn})
        if len(ds) > MAX_DETAILS:
            drop = next((d for d in ds if d["k"] != "?"), ds[0])
            ds.remove(drop)
        return True

    def details(self, nid: str) -> list[dict]:
        """A topic's details, newest first, open questions before the rest."""
        ds = list(reversed(self.nodes[nid].get("d") or []))
        return [d for d in ds if d["k"] == "?"] + [d for d in ds if d["k"] != "?"]

    def key(self, nid: str) -> str:
        """The map box's one key figure: a number from the newest turn with numbers, else the newest decision."""
        ds = self.nodes[nid].get("d") or []
        nums = [d for d in ds if d["k"] == "#"]
        if nums:   # the first number of the newest turn that had any (the clause it was said in leads)
            last = max(d["turn"] for d in nums)
            return key_figure(next(d for d in nums if d["turn"] == last)["t"])
        d = next((d for d in reversed(ds) if d["k"] == "d"), None)
        return key_figure(d["t"]) if d else ""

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
        if hint == "trail":
            hint = "decide"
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
        style = "decide" if style == "trail" else style
        self.pinned = style if style in STYLES else None

    # ---------------- Mermaid ----------------
    def _scope(self, sid: str) -> "TopicMap":
        """A view of one subject's map: its topics, its turns and the comparison cells said in those turns."""
        sub = TopicMap.__new__(TopicMap)
        sub.__dict__ = dict(self.__dict__)
        keep = {k for k in self.order if self.subject_of(k) == sid}
        sub.nodes = {k: self.nodes[k] for k in keep}
        sub.order = [k for k in self.order if k in keep]
        sub.turn_topic = {t: k for t, k in self.turn_topic.items() if k in keep}
        sub.cells = [c for c in self.cells if c.get("turn") in sub.turn_topic]
        return sub

    def mermaid(self, style: str, narrow: bool = True) -> str | None:
        """One diagram per unrelated subject, joined by MAP_SPLIT; each after the first starts with a
        "%% map: label %%" line naming its subject."""
        if self.empty():
            return None
        name = {"explore": "_explore", "trail": "_decide", "decide": "_decide",
                "plan": "_plan_stack" if narrow else "_plan", "compare": "_compare"}[style]
        subs = self.subjects()
        if len(subs) <= 1:
            return getattr(self, name)()
        parts = []
        for sid in subs:
            src = getattr(self._scope(sid), name)()
            if src:
                parts.append(f"%% map: {_clean_label(self.nodes[sid]['l'])} %%\n{src}")
        return MAP_SPLIT.join(parts) or None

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
            lab = _q(n["l"]) if depth == 0 else _qk(n["l"], self.key(nid))
            out.append(pad + f"n_{nid}" + (f"(({lab}))" if depth == 0 else f"({lab})"))
            out.append(pad + "  :::" + self.status(n))
            for k in self.children(nid):
                if depth < 5:
                    walk(k, depth + 1)
        walk(self.subjects()[0], 0)   # mermaid() hands each subject its own map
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
            out.append(f"  n_{k}[{_qk(self.nodes[k]['l'], self.key(k))}]")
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
            out.append(f"  n_{k}" + (f"{{{_q(n['q'])}}}" if n.get("q") else f"[{_qk(n['l'], self.key(k))}]"))
            cls[self.status(n)].append(f"n_{k}")
            drawn.add(k)
            if i:
                out.append(f"  n_{path[i - 1]} --> n_{k}")
            if n.get("q"):
                for c in self.children(k):
                    if c in path:
                        continue
                    cn = self.nodes[c]
                    out.append(f"  n_{c}[{_qk(cn['l'], self.key(c))}]")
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
                out.append(f"    n_{k}[{_qk(self.nodes[k]['l'], self.key(k))}]")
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
                         "turn": n.get("cov") or n.get("sug", 0), "key": self.key(nid),
                         "details": [{"k": d["k"], "t": d["t"], "turn": d["turn"]} for d in self.details(nid)]})
            for k in self.children(nid):
                walk(k, depth + 1)
        for r in [k for k in self.order if not self.nodes[k].get("p")]:
            walk(r, 0)
        return rows

    def event(self) -> dict:
        maps = {}
        for s in SHOWN:
            try:
                maps[s] = self.mermaid(s, narrow=True)
            except Exception:
                maps[s] = None
        return {"t": "topicmap", "turn": self.turn, "auto": self.auto, "style": self.style(), "pinned": self.pinned,
                "reason": f"Pinned to {STYLE_NAMES[self.pinned]} for this talk" if self.pinned else self.reason,
                "maps": maps, "outline": self.outline(), "subjects": len(self.subjects()), "ms": round(self.last_ms)}

    def to_state(self) -> dict:
        return {"nodes": self.nodes, "order": self.order, "turn_topic": self.turn_topic, "cells": self.cells,
                "turn": self.turn, "auto": self.auto, "pinned": self.pinned, "alias": self.alias,
                "said": sorted(self.said)}

    @classmethod
    def from_state(cls, d: dict) -> "TopicMap":
        tm = cls()
        try:
            tm.nodes = {str(k): dict(v) for k, v in (d.get("nodes") or {}).items()}
            tm.order = [k for k in d.get("order") or [] if k in tm.nodes]
            tm.turn_topic = {int(k): v for k, v in (d.get("turn_topic") or {}).items()}
            tm.cells = list(d.get("cells") or [])
            tm.alias = {str(k): str(v) for k, v in (d.get("alias") or {}).items() if v in tm.nodes}
            tm.said = {str(x) for x in d.get("said") or []}
            tm.turn = int(d.get("turn") or 0)
            tm.auto = d.get("auto") if d.get("auto") in STYLES else "explore"
            tm.pinned = d.get("pinned") if d.get("pinned") in STYLES else None
            tm.auto = "decide" if tm.auto == "trail" else tm.auto
            tm.pinned = "decide" if tm.pinned == "trail" else tm.pinned
            tm.reason = "Auto: " + _REASON[tm.auto]
        except (TypeError, ValueError, AttributeError):
            return cls()
        return tm

    @staticmethod
    def _bright(src: str) -> str:
        """A diagram in the vault's bright style (Obsidian draws without the app's CSS)."""
        if src.startswith(("flowchart", "block-beta")):
            return re.sub(r"  classDef (cov|cur|sug|gap|head|rowh) stroke-width:1px", lambda m: "  classDef " + m.group(1) + " " + {
                "cov": "fill:#7dd3fc,stroke:#0c4a6e,color:#0b0b0d",
                "cur": "fill:#fde047,stroke:#713f12,color:#0b0b0d,stroke-width:2px",
                "sug": "fill:#ffffff,stroke:#9ca3af,color:#4b5563,stroke-dasharray:4 3",
                "gap": "fill:#ffffff,stroke:#9ca3af,color:#4b5563,stroke-dasharray:4 3",
                "head": "fill:#c4b5fd,stroke:#4c1d95,color:#0b0b0d",
                "rowh": "fill:#86efac,stroke:#14532d,color:#0b0b0d"}[m.group(1)], src)
        if src.startswith("mindmap"):
            # mindmap classes: mark the suggestions in the label instead
            lines = src.splitlines()
            for i, l in enumerate(lines):
                if l.strip() == ":::sug" and i > 0:
                    lines[i - 1] = re.sub(r'\("', '("○ ', lines[i - 1], count=1)
            return "\n".join(l for l in lines if not l.strip().startswith(":::"))
        return src

    def note_section(self) -> str:
        """The map for the session note: Mermaid in the vault's bright style, the lists, and the state (hidden)."""
        if self.empty():
            return ""
        style = self.style()
        everything = self.mermaid(style, narrow=False) or self.mermaid("explore", narrow=False) or ""
        parts = everything.split(MAP_SPLIT)
        blocks: list[str] = []
        for part in parts:
            title, _, rest = part.partition("\n") if part.startswith("%% map: ") else ("", "", part)
            if len(parts) > 1:   # v0.13.1: unrelated subjects are separate maps, each under its own heading
                blocks += ["### " + title[len("%% map: "):].rstrip(" %"), ""]
            blocks += ["```mermaid", self._bright(rest), "```", ""]
        covered = [self.nodes[k]["l"] for k in self.order if self.nodes[k].get("cov")]
        open_ = [self.nodes[k]["l"] for k in self.open_suggestions()]
        mark = {"#": "#", "r": "→", "?": "?", "d": "✓"}
        det = []
        for k in self.order:
            ds = self.details(k)
            if ds and self.nodes[k].get("cov"):
                det.append(f"- **{self.nodes[k]['l']}**: " + " · ".join(f"{mark.get(d['k'], '')} {d['t']}" for d in ds))
        state = json.dumps(self.to_state(), ensure_ascii=False, separators=(",", ":")).replace("%%", "% %")
        return "\n".join([
            "%% topic-map start %%",
            "## Conversation map", "",
            f"Style: {STYLE_NAMES[style]}" + (" (picked by hand)" if self.pinned else " (picked by Juno)"), "",
            *blocks,
            "**Talked about:** " + (", ".join(covered) or "nothing yet"), "",
            "**Still to explore:** " + (", ".join(open_) or "nothing open"), "",
            *(["**Details:** # number · → reason · ? open · ✓ decided", "", *det, ""] if det else []),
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
              chunk: int = 32, burst: int = 2, max_tokens: int = 170, early=None):
        """`done(text)` gets everything the talker wrote. With `early`, the topic lines are handed over as soon
        as the talker starts its D lines, so the map does not wait for the details (v0.13)."""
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
                if early is not None and "early_ms" not in stats:
                    m_ = re.search(r"(?:^|\n)\s*D\s", text)
                    if m_:
                        stats["early_ms"] = (time.perf_counter() - t_wall) * 1000
                        stats["early_len"] = m_.start()
                        early(text[:m_.start()])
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
