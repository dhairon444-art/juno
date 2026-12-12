"""v0.17 Conversation map extras (owner's picks, 12 Dec 2026): what History's map shows beyond the topics.

The topic map itself is written during the talk (topic_map.py). This module adds, AFTER the talk, the parts that need
a model to think: the Why/How ladder for each subject (5 whys up, how-steps down), the suggested next questions with
a one-line reason each, the talk's overall aim, and the one or two History subjects it belongs to. It runs as one
extra call after the Recap (never during a talk, and it gives way the moment a new talk starts), or in a quiet moment
for an older note that has a topic map but no extras yet. Nothing here runs while Juno is answering.

The result is saved in the note as one hidden line, so History and kept map panels read it without the engine:
    %% map-extra start %%
    %% juno-map-extra {"v":1,"subjects":[...],"aim":"...","ladders":[...],"next":[...]} %%
    %% map-extra end %%
"""
from __future__ import annotations

import json
import os
import re
from pathlib import Path

from recap import timed_transcript, topics_block, transcript_lines

START, END = "%% map-extra start %%", "%% map-extra end %%"
LINE = re.compile(r"%% juno-map-extra (\{.*?\}) %%")
MAX_TRANSCRIPT = 9000
MAX_WHY = 5
MAX_HOW = 3
MAX_KIDS = 3
MAX_NEXT = 3
MAX_SUBJECTS = 2

PROMPT = """You help a user review a saved voice conversation they had with their assistant Juno. Read the topic map,
the transcript and what is known about the user, then answer with ONE JSON object and nothing else:

{{"subjects": ["1 or 2 short subject names for grouping talks, 1 to 3 words each"],
 "aim": "the user's overall aim in this talk, under 12 words",
 "ladders": [{{"topic": "the main topic of one subject, copied exactly from the topic map",
   "why": [{{"t": "why this matters to the user, one short line", "src": "said mm:ss | memory | inferred | ask"}}],
   "how": [{{"t": "a way to move this forward, one short line", "src": "said mm:ss | memory | inferred | ask",
            "kids": ["a smaller concrete step, one short line"]}}]}}],
 "next": [{{"q": "a question the user could ask next", "why": "why it is worth asking, under 14 words",
           "from": "where it comes from, e.g. From the talk, Still open in the note, From your goal in memory"}}]}}

Rules:
- why: a 5 Whys chain going UP from the topic to the user's purpose. Rung 1 is the nearest reason, each next rung
  answers "why does that matter?". At most 5 rungs, usually 2 to 4. Stop when the purpose is clear.
- how: going DOWN to means and next steps. At most 3 distinct branches with no overlap, each with at most 3 kids.
- src: "said mm:ss" when it was said in the talk (copy the transcript time exactly), "memory" when it comes from what
  is known about the user, "inferred" when it follows plainly from the talk, "ask" when it is a question worth asking
  that nobody answered yet (write it as a question ending in ?).
- One ladder per separate subject of the talk, at most 3. Skip subjects that were only small talk.
- next: exactly 3 suggestions, from the talk's open questions and its aim. Never repeat a topic already covered.
- subjects: reuse a name from the list of existing subjects when it fits; otherwise a new plain name.
- Only what the talk and the known facts support. No advice beyond them, no invented numbers, no filler.
- If the talk was only a greeting or small talk, answer {{"skip": true}}.

Existing subjects: {subjects}

Known about the user:
{profile}

Topic map:
{topics}

Transcript:
{transcript}
"""


def _clean(s: object, words: int = 18) -> str:
    t = re.sub(r"\s+", " ", str(s or "")).strip().strip('"').strip()
    t = re.sub(r"[*_`#|<>\[\]{}]", "", t)
    w = t.split(" ")
    return " ".join(w[:words]) + ("…" if len(w) > words else "") if t else ""


def _src(s: object, times: set[str]) -> str:
    t = str(s or "").strip().lower()
    m = re.search(r"(\d{1,3}:\d\d)", t)
    if m:
        mm = m.group(1).zfill(5) if len(m.group(1)) == 4 else m.group(1)
        return f"said {mm}" if mm in times or not times else "inferred"
    if "memory" in t:
        return "memory"
    if "ask" in t or "question" in t:
        return "ask"
    return "inferred"


def topic_labels(note_text: str) -> list[str]:
    m = re.search(r"%% juno-topics (\{.*?\}) %%", note_text or "")
    if not m:
        return []
    try:
        st = json.loads(m.group(1))
    except ValueError:
        return []
    nodes = st.get("nodes") or {}
    return [nodes[k]["l"] for k in st.get("order") or [] if isinstance(nodes.get(k), dict) and nodes[k].get("l")]


def profile_excerpt(vault: Path | None, limit: int = 700) -> str:
    """The user's goals and situation from Profile.md (short; the why chain needs the purpose, not the whole file)."""
    if vault is None:
        return "(nothing saved)"
    try:
        text = (vault / "Profile.md").read_text(encoding="utf-8")
    except OSError:
        return "(nothing saved)"
    lines = [l.strip() for l in text.splitlines() if l.strip().startswith(("-", "*")) and len(l.strip()) > 4]
    goals = [l for l in lines if re.search(r"\b(goal|aim|want|plan|looking for|job|role|study|career|search)\b", l, re.I)]
    out, n = [], 0
    for l in goals + [l for l in lines if l not in goals]:
        if n + len(l) > limit:
            break
        out.append(l)
        n += len(l) + 1
    return "\n".join(out) or "(nothing saved)"


def known_subjects(sessions: Path | None, limit: int = 40) -> list[str]:
    """Subject names already used in other notes (newest notes first), so the model reuses them."""
    if sessions is None or not sessions.is_dir():
        return []
    seen: dict[str, str] = {}
    try:
        files = sorted(sessions.rglob("*.md"), key=lambda p: p.stat().st_mtime, reverse=True)[:400]
    except OSError:
        return []
    for p in files:
        try:
            ex = read_extra(p.read_text(encoding="utf-8"))
        except OSError:
            continue
        for s in (ex or {}).get("subjects") or []:
            k = s.lower()
            if k not in seen:
                seen[k] = s
        if len(seen) >= limit:
            break
    return list(seen.values())


def build_prompt(note_text: str, vault: Path | None = None, subjects: list[str] | None = None) -> str | None:
    """None when there is nothing to think about (no topic map, or no transcript)."""
    if "%% juno-topics " not in (note_text or ""):
        return None
    lines = transcript_lines(note_text)
    if len([1 for _, sp, _ in lines if sp == "You"]) < 1:
        return None
    return PROMPT.format(subjects=", ".join(subjects or []) or "(none yet)", profile=profile_excerpt(vault),
                         topics=topics_block(note_text), transcript=timed_transcript(lines, MAX_TRANSCRIPT))


def _close(prefix: str) -> str | None:
    """The brackets that close a JSON prefix cut right after a complete value (None inside a string)."""
    stack, in_str, esc = [], False, False
    for ch in prefix:
        if in_str:
            if esc:
                esc = False
            elif ch == "\\":
                esc = True
            elif ch == '"':
                in_str = False
        elif ch == '"':
            in_str = True
        elif ch in "{[":
            stack.append("}" if ch == "{" else "]")
        elif ch in "}]":
            if not stack:
                return None
            stack.pop()
    if in_str:
        return None
    return "".join(reversed(stack))


def _salvage(s: str) -> dict | None:
    """v0.19: a reply cut off by the token cap (the 0.18.0 'Sunday hike' talk) keeps every complete part: cut back
    to the last closed value and close the open brackets."""
    cuts = [i + 1 for i, ch in enumerate(s) if ch in '}]"'][::-1][:400]
    for i in cuts:
        pre = s[:i].rstrip()
        closers = _close(pre)
        if closers is None:
            continue
        pre = re.sub(r"[,:]\s*$", "", pre)
        try:
            obj = json.loads(pre + closers)
        except ValueError:
            continue
        if isinstance(obj, dict):
            return obj
    return None


def classify(out: str) -> tuple[str, dict | None]:
    """What the model wrote: ("ok", obj), ("cut", obj salvaged from a truncated reply), ("skip", None) when it chose
    to skip, ("parse", None) when no JSON object could be read."""
    out = re.sub(r"<think>.*?</think>", "", out or "", flags=re.S)
    out = re.sub(r"```(?:json)?", "", out)
    s = out.find("{")
    if s < 0:
        return "parse", None
    try:
        obj, _ = json.JSONDecoder().raw_decode(out[s:])
        kind = "ok"
    except ValueError:
        obj, kind = _salvage(out[s:]), "cut"
        if obj is None:
            return "parse", None
    if not isinstance(obj, dict):
        return "parse", None
    if obj.get("skip") and not (obj.get("ladders") or obj.get("next")):
        return "skip", None
    return kind, obj


def parse_output(out: str, note_text: str) -> dict | None:
    """The model's JSON, cleaned and capped. None when it said skip or wrote nothing usable."""
    _, obj = classify(out)
    if obj is None:
        return None
    times = {t for t, _, _ in transcript_lines(note_text)}
    labels = topic_labels(note_text)
    low = {l.lower(): l for l in labels}

    def as_topic(t: object) -> str:
        c = _clean(t, 8)
        if c.lower() in low:
            return low[c.lower()]
        hit = next((l for l in labels if c and (c.lower() in l.lower() or l.lower() in c.lower())), None)
        return hit or c

    ladders = []
    for lad in (obj.get("ladders") or [])[:3]:
        if not isinstance(lad, dict):
            continue
        topic = as_topic(lad.get("topic"))
        why = []
        for w in (lad.get("why") or [])[:MAX_WHY]:
            w = w if isinstance(w, dict) else {"t": w}
            t = _clean(w.get("t"))
            if t and all(t.lower() != x["t"].lower() for x in why):
                why.append({"t": t, "src": _src(w.get("src"), times)})
        how = []
        for h in (lad.get("how") or [])[:MAX_HOW]:
            h = h if isinstance(h, dict) else {"t": h}
            t = _clean(h.get("t"))
            if not t:
                continue
            kids = [_clean(k) for k in (h.get("kids") or [])[:MAX_KIDS] if _clean(k)]
            how.append({"t": t, "src": _src(h.get("src"), times), "kids": kids})
        if topic and (why or how):
            ladders.append({"topic": topic, "why": why, "how": how})
    covered = {l.lower() for l in labels}
    nxt = []
    for n in (obj.get("next") or [])[:MAX_NEXT + 2]:
        if not isinstance(n, dict):
            continue
        q = _clean(n.get("q"), 14)
        if not q or q.lower().rstrip("?") in covered or any(q.lower() == x["q"].lower() for x in nxt):
            continue
        nxt.append({"q": q, "why": _clean(n.get("why"), 16), "from": _clean(n.get("from"), 10)})
        if len(nxt) == MAX_NEXT:
            break
    subjects = []
    for sname in (obj.get("subjects") or [])[:MAX_SUBJECTS]:
        c = _clean(sname, 4).rstrip(".")
        if c and c.lower() not in [x.lower() for x in subjects]:
            subjects.append(c[:1].upper() + c[1:])
    if not (ladders or nxt or subjects):
        return None
    return {"v": 1, "subjects": subjects, "aim": _clean(obj.get("aim"), 14), "ladders": ladders, "next": nxt}


def read_extra(note_text: str) -> dict | None:
    m = LINE.search(note_text or "")
    if not m:
        return None
    try:
        d = json.loads(m.group(1))
        return d if isinstance(d, dict) else None
    except ValueError:
        return None


def put_extra(text: str, extra: dict) -> str:
    """The hidden section, replacing an old one; a new one goes before the transcript."""
    body = json.dumps(extra, ensure_ascii=False, separators=(",", ":")).replace("%%", "% %")
    section = f"{START}\n%% juno-map-extra {body} %%\n{END}\n"
    i, j = text.find(START), text.find(END)
    if i >= 0 and j > i:
        return text[:i] + section.rstrip("\n") + text[j + len(END):]
    k = text.find("\n## Transcript")
    if k < 0:
        return text.rstrip("\n") + "\n\n" + section
    return text[:k + 1] + section + "\n" + text[k + 1:]


MAX_TRIES = 2


def write_extra(note: Path, out: str) -> str:
    """Saves the extras and says what happened: "ok", "cut" (salvaged from a reply cut off by the token cap),
    "skip" (the model said the talk was only small talk) or "parse" (nothing usable could be read)."""
    text = note.read_text(encoding="utf-8")
    kind, _ = classify(out)
    extra = parse_output(out, text)
    if extra is None:
        if kind == "skip":
            # Remember that this talk had nothing to add, so the quiet-moment backfill does not ask again.
            extra = {"v": 1, "skip": True, "by": "model"}
        else:
            # Not the model's choice: a failed try, which the backfill repeats up to MAX_TRIES times.
            kind = "parse"
            extra = {"v": 1, "skip": True, "failed": int((read_extra(text) or {}).get("failed") or 0) + 1}
    tmp = note.with_name("." + note.name + ".tmp")
    tmp.write_text(put_extra(text, extra), encoding="utf-8")
    os.replace(tmp, note)
    return kind


def needs_extra(note_text: str) -> bool:
    if "%% juno-topics " not in (note_text or ""):
        return False
    ex = read_extra(note_text)
    if ex is None:
        return True
    if not ex.get("skip"):
        return False
    if "failed" in ex:
        return int(ex.get("failed") or 0) < MAX_TRIES
    # v0.19: a bare skip marker was written by 0.17/0.18, which wrote one for a cut-off reply too. It is tried again
    # when the talk had a real topic map (two topics or more); a small-talk note has none.
    return "by" not in ex and len(topic_labels(note_text)) >= 2


def backlog(sessions: Path | None, limit: int = 1, newest: int = 60) -> list[Path]:
    """Older notes with a topic map but no extras yet, newest first (the quiet-moment backfill takes one at a time)."""
    if sessions is None or not sessions.is_dir():
        return []
    out = []
    try:
        files = sorted(sessions.rglob("*.md"), key=lambda p: p.stat().st_mtime, reverse=True)[:newest]
    except OSError:
        return []
    for p in files:
        try:
            if needs_extra(p.read_text(encoding="utf-8")):
                out.append(p)
        except OSError:
            continue
        if len(out) >= limit:
            break
    return out
