"""v0.13: the Recap section of a session note (History option B, owner's pick).

After a talk ends, one extra model call (after the summary call, never during a talk) writes a Recap in plain
Markdown: an "At a glance" table, one heading per topic with bullets or a small table, and the key moments with
their times. The key moment times become Obsidian block links ([[#^t0206|02:06]]) to the transcript line, which
gets a block id line (^t0206) after it. History reads the same section, so the app and Obsidian show one note.
"""
from __future__ import annotations

import json
import os
import re
from pathlib import Path

START, END = "%% recap start %%", "%% recap end %%"
LABEL = re.compile(r"^\*\*\[(\d+:\d\d)\] ([^:]+):\*\*(.*)$")
BLOCK_ID = re.compile(r"^\^t\d+[a-z]?$")
MAX_TRANSCRIPT = 16000

RECAP_PROMPT = """You write the Recap section of a saved voice conversation between a user and Juno, for the user to read later.
Write Markdown only, in exactly this structure, with nothing before or after it:

| At a glance | |
| --- | --- |
| Decided | what the user decided, or "nothing yet" |
| Still open | questions or tasks left open, separated by " · ", or "nothing" |
| Key numbers | at most 4 of the most useful numbers that were said, separated by " · ", or "none" |

### <topic> (mm:ss)
- 1 to 4 short bullets with the points, numbers, reasons and open questions said about this topic

### Key moments
- mm:ss what happened, in under 12 words

Rules:
- One ### heading per topic that was really discussed, in the order they came up, at most 8. Use the topic map's
  names when they fit. The time after a heading is the time of the line where that topic started.
- When options or items were compared on the same points, put a small Markdown table under that topic instead of
  bullets (at most 5 rows and 4 columns).
- 3 to 6 key moments: questions that set the direction, turning points, decisions.
- Every time must be copied exactly from a transcript line's [mm:ss]. Never invent a time.
- Only what was actually said. Copy numbers exactly. No advice, no new facts, no filler, no "the user asked".
- Short plain sentences. No bold, no emoji, no links, no code blocks.
- If the conversation was only a greeting or small talk with nothing worth reviewing, answer with the single word SKIP.

Summary of the conversation:
{summary}

Topic map (topics talked about, with the details saved for each):
{topics}

Transcript:
{transcript}
"""


def _tid(t: str) -> str:
    return "t" + t.replace(":", "")


def transcript_lines(text: str) -> list[tuple[str, str, str]]:
    """(time, speaker, text) for each transcript line; tables and lists saved under a reply are added to its text."""
    m = re.search(r"^## Transcript\s*$", text, re.M)
    if not m:
        return []
    body = text[m.end():]
    nxt = re.search(r"^## ", body, re.M)
    if nxt:
        body = body[:nxt.start()]
    out: list[list[str]] = []
    for raw in body.splitlines():
        lm = LABEL.match(raw)
        if lm:
            out.append([lm.group(1), lm.group(2), lm.group(3).strip()])
        elif out and raw.strip() and not BLOCK_ID.match(raw.strip()) and not raw.startswith("*Continued "):
            out[-1][2] += "\n" + raw.rstrip()
    return [(a, b, c.strip()) for a, b, c in out]


def timed_transcript(lines: list[tuple[str, str, str]], limit: int = MAX_TRANSCRIPT) -> str:
    """The transcript with its times; long replies are shortened first so the whole talk fits."""
    def build(cap: int | None) -> str:
        rows = []
        for t, sp, tx in lines:
            if cap and sp != "You" and len(tx) > cap:
                tx = tx[:cap].rsplit(" ", 1)[0] + " …"
            rows.append(f"[{t}] {sp}: {tx}")
        return "\n".join(rows)
    for cap in (None, 900, 500, 300, 180):
        s = build(cap)
        if len(s) <= limit:
            return s
    s = build(120)
    return s[:limit // 3] + "\n…\n" + s[-(2 * limit) // 3:]


def topics_block(text: str) -> str:
    """The saved topic map as short lines: covered topics with their details, then open suggestions."""
    m = re.search(r"%% juno-topics (\{.*?\}) %%", text or "")
    if not m:
        return "(no topic map)"
    try:
        st = json.loads(m.group(1))
    except ValueError:
        return "(no topic map)"
    nodes = st.get("nodes") or {}
    rows, open_ = [], []
    for k in st.get("order") or []:
        n = nodes.get(k) or {}
        if not n.get("l"):
            continue
        if not n.get("cov"):
            open_.append(n["l"])
            continue
        rows.append(f"- {n['l']}")
        for d in (n.get("d") or [])[-6:]:
            if isinstance(d, dict) and d.get("t"):
                rows.append(f"  {d.get('k', '-')} {d['t']}")
    cells = [c for c in st.get("cells") or [] if isinstance(c, dict) and c.get("v")]
    if cells:
        rows.append("Compared: " + "; ".join(f"{c.get('o', '')} / {c.get('k', '')}: {c['v']}" for c in cells[:24]))
    if open_:
        rows.append("Not talked about yet: " + ", ".join(open_[:8]))
    return "\n".join(rows) or "(no topic map)"


def build_recap_prompt(note_text: str, summary: str) -> str | None:
    lines = transcript_lines(note_text)
    if not lines:
        return None
    return RECAP_PROMPT.format(summary=summary or "(none)", topics=topics_block(note_text),
                               transcript=timed_transcript(lines))


def _secs(t: str) -> int:
    a, b = t.split(":")
    return int(a) * 60 + int(b)


def _snap(t: str, times: list[str]) -> str | None:
    """The transcript time a model time means: exact, else the nearest line within 20 s."""
    if t in times:
        return t
    try:
        s = _secs(t)
    except ValueError:
        return None
    best = min(times, key=lambda x: abs(_secs(x) - s), default=None)
    return best if best is not None and abs(_secs(best) - s) <= 20 else None


def finalize_recap(out: str, times: list[str]) -> tuple[str, list[str]]:
    """Clean the model's Markdown and link key moment times to the transcript. Returns (recap, linked times)."""
    out = re.sub(r"<think>.*?</think>", "", out or "", flags=re.S).strip()
    out = re.sub(r"^```(?:markdown|md)?\s*\n(.*?)\n```\s*$", r"\1", out, flags=re.S).strip()
    if not out or re.match(r"^\W*SKIP\b", out, re.I) or len(out) < 40:
        return "", []
    i = out.find("| At a glance")
    if i < 0:
        i = out.find("|")
    if i > 0:
        out = out[i:]
    linked: list[str] = []
    lines_out, in_moments = [], False
    for ln in out.splitlines():
        s = ln.strip()
        if s.startswith("#"):
            in_moments = bool(re.match(r"^#+\s*key moments", s, re.I))
            ln = re.sub(r"^#{1,6}\s*", "### ", s)
            hm = re.search(r"\((\d+:\d\d)\)\s*$", ln)
            if hm:
                t = _snap(hm.group(1), times)
                ln = ln[:hm.start()].rstrip() + (f" ({t})" if t else "")
        elif in_moments and re.match(r"^[-*]\s", s):
            mm = re.match(r"^[-*]\s+[\[(*]*(\d+:\d\d)[\])*]*\s*[-–—:·]?\s*(.*)$", s)
            if mm:
                t = _snap(mm.group(1), times)
                if not t:
                    continue    # a moment with a time that is not in the transcript: dropped, never guessed
                ln = f"- [[#^{_tid(t)}|{t}]] {mm.group(2).strip()}"
                linked.append(t)
        lines_out.append(ln.rstrip())
    out = re.sub(r"\n{3,}", "\n\n", "\n".join(lines_out)).strip()
    out = out.replace("%%", "%")
    return _topics_in_time_order(out), linked


def _topics_in_time_order(md: str) -> str:
    """Topic sections in the order they came up (by the time on each heading); Key moments stays last."""
    parts = re.split(r"(?m)^(?=### )", md)
    head, secs = parts[0], parts[1:]
    topics = [x for x in secs if not re.match(r"### key moments", x, re.I)]
    rest = [x for x in secs if re.match(r"### key moments", x, re.I)]

    def when(sec: str) -> int:
        m = re.match(r"### .*\((\d+:\d\d)\)\s*$", sec.splitlines()[0])
        return _secs(m.group(1)) if m else 10 ** 6
    topics.sort(key=when)   # stable: sections without a time keep their place at the end
    return "".join([head] + [x.rstrip("\n") + "\n\n" for x in topics + rest]).strip()


def add_block_ids(text: str, times: list[str]) -> str:
    """A ^tMMSS line at the end of the first transcript paragraph with each time, so Obsidian links reach it."""
    want = {_tid(t) for t in times}
    lines = text.split("\n")
    have = {l.strip()[1:] for l in lines if BLOCK_ID.match(l.strip())}
    want -= have
    if not want:
        return text
    m = next((i for i, l in enumerate(lines) if l.strip() == "## Transcript"), None)
    if m is None:
        return text
    i = m + 1
    while i < len(lines) and want:
        if lines[i].startswith("## "):
            break
        lm = LABEL.match(lines[i])
        if lm and _tid(lm.group(1)) in want:
            tid = _tid(lm.group(1))
            want.discard(tid)
            j = i + 1
            while j < len(lines) and lines[j].strip() and not LABEL.match(lines[j]) and not lines[j].startswith("## "):
                j += 1
            if j < len(lines) and BLOCK_ID.match(lines[j].strip()):
                i = j + 1
                continue
            lines.insert(j, "^" + tid)
            i = j + 1
            continue
        i += 1
    return "\n".join(lines)


def put_recap(text: str, recap: str, times: list[str]) -> str:
    """The Recap section, replacing an old one; new ones go after the topic map, before the transcript.
    It replaces the older optional 'Key points' section."""
    section = f"{START}\n## Recap\n\n{recap.strip()}\n\n{END}\n"
    i, j = text.find(START), text.find(END)
    if i >= 0 and j > i:
        text = text[:i] + section.rstrip("\n") + text[j + len(END):]
    else:
        k = text.find("\n## Transcript")
        if k < 0:
            return text
        text = text[:k + 1] + section + "\n" + text[k + 1:]
    text = re.sub(r"\n## Key points\n.*?(?=\n## |\n%% recap start)", "\n", text, flags=re.S)
    return add_block_ids(text, times)


def write_recap(note: Path, out: str) -> int:
    """Clean the model output and write it into the note. Returns the number of linked key moments, -1 if skipped."""
    text = note.read_text(encoding="utf-8")
    times = [t for t, _, _ in transcript_lines(text)]
    recap, linked = finalize_recap(out, times)
    if not recap:
        return -1
    new = put_recap(text, recap, linked)
    tmp = note.with_name("." + note.name + ".tmp")
    tmp.write_text(new, encoding="utf-8")
    os.replace(tmp, note)
    return len(linked)
