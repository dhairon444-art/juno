"""What a voice reply shows instead of saying: tables, checklists and link lists (v0.11.1).

Before 0.11.1 a reply's bare Markdown table ("| Phone | Price |" lines with no ``` fence) streamed straight into
the voice: the pipes were stripped and the cells read aloud, and nothing reached the screen. The thinker's format
guide asks for exactly that kind of table, so a table request routed to it was spoken, never shown.
`ScreenSplitter` takes the reply as it streams and lifts those lines out for the screen; everything else passes
through in order (``` fences pass untouched: the caller already shows them).

`wants_format` spots a request for a table, diagram, chart, checklist, list or code ("in a table", "tabular
format", "make a chart"), typed or spoken, so the turn can tell the model to show it and the trivial-block filter
can keep a small table the owner asked for.

Pure Python, no model imports: tools/test_screen_text.py runs it without a GPU.
"""
from __future__ import annotations

import re

_CHECK = re.compile(r"[-*] \[[ xX]\](\s|$)")
_LINK = re.compile(r"[-*] \[[^\]]+\]\(https?://")


def line_kind(line: str) -> str | None:
    """'table', 'markdown' (a checklist row) or 'links' for a line that belongs on screen, else None."""
    t = line.strip()
    if t.startswith("|"):
        return "table"
    if _CHECK.match(t):
        return "markdown"
    if _LINK.match(t):
        return "links"
    return None


def _maybe_screen(head: str) -> bool:
    """The start of a line that may still turn out to be a screen line: wait for the rest of it."""
    return (not head.strip() or head.startswith(("|", "- [", "* ["))
            or "- [".startswith(head) or "* [".startswith(head))


class ScreenSplitter:
    """Feed a voice reply piece by piece; get back (text to speak, [(kind, block), ...] to show).

    Screen lines (table rows, checklist rows, Markdown link bullets) are collected per run of the same kind and
    handed over when the run ends; a line is only judged once it is complete, so a half-streamed row is never
    spoken. Text inside ``` fences passes through unchanged, or, with take_fences, comes back as a ("fence", inner)
    block (the inner text starts with the fence's tag line, e.g. "table\n| a | b |")."""

    def __init__(self, take_fences: bool = False) -> None:
        self.take_fences = take_fences
        self.fbuf = ""
        self.hold = ""
        self.fence = False
        self.bol = True
        self.group: tuple[str, list[str]] | None = None

    def _close(self, shown: list) -> None:
        if self.group:
            shown.append((self.group[0], "\n".join(self.group[1])))
        self.group = None

    def feed(self, piece: str, final: bool = False) -> tuple[str, list[tuple[str, str]]]:
        s = self.hold + piece
        self.hold = ""
        out: list[str] = []
        shown: list[tuple[str, str]] = []
        while s:
            if self.fence:
                i = s.find("```")
                if i < 0:
                    k = 0 if final else min(2, len(s) - len(s.rstrip("`")))
                    if self.take_fences:
                        self.fbuf += s[:len(s) - k]
                    else:
                        out.append(s[:len(s) - k])
                    self.hold = s[len(s) - k:]
                    break
                if self.take_fences:
                    shown.append(("fence", self.fbuf + s[:i]))
                    self.fbuf = ""
                else:
                    out.append(s[:i + 3])
                s = s[i + 3:]
                self.fence, self.bol = False, False
                continue
            if self.bol:
                nl = s.find("\n")
                line = s if nl < 0 else s[:nl]
                head = line.lstrip(" \t")
                complete = nl >= 0 or final
                if not complete and _maybe_screen(head):
                    self.hold = s          # wait for the whole line before deciding
                    break
                kind = line_kind(line)
                if kind:
                    if self.group and self.group[0] != kind:
                        self._close(shown)
                    if not self.group:
                        self.group = (kind, [])
                    self.group[1].append(line.strip())
                    s = "" if nl < 0 else s[nl + 1:]
                    continue
                self._close(shown)
                if not head.strip() and nl >= 0:
                    out.append(s[:nl + 1])   # a blank line ends a run and stays a line break
                    s = s[nl + 1:]
                    continue
                self.bol = False
                continue
            i = s.find("```")
            nl = s.find("\n")
            if i >= 0 and (nl < 0 or i < nl):
                out.append(s[:i] if self.take_fences else s[:i + 3])
                s = s[i + 3:]
                self.fence = True
                continue
            if nl >= 0:
                out.append(s[:nl + 1])
                s = s[nl + 1:]
                self.bol = True
                continue
            k = 0 if final else min(2, len(s) - len(s.rstrip("`")))
            out.append(s[:len(s) - k])
            self.hold = s[len(s) - k:]
            break
        if final:
            if self.fence and self.take_fences:
                if (self.fbuf + self.hold).strip():
                    shown.append(("fence", self.fbuf + self.hold))   # an unfinished block: shown, never spoken
                self.fbuf = self.hold = ""
            if self.hold:
                out.append(self.hold)
                self.hold = ""
            self._close(shown)
        return "".join(out), shown


# "in a table", "tabular format", "as a chart", "draw a flowchart", "make me a checklist", "show the code".
_W = r"(\w+ ){0,2}"   # up to two words between: "a quick comparison table"
_FORMATS = [
    ("table", rf"\b(tabular|tabulate|spreadsheet|side[- ]by[- ]side)\b|\b(in|into|as) (a |the |one )?{_W}tables?\b|"
              rf"\b(make|give|show|draw|create|build|do|put|want|need) (me |us |it |them |this |that )?(in )?(a |the )?{_W}tables?\b|"
              r"\btable (format|form|view|layout)\b|"
              r"^\W*(a |as a |in a )?tables?( (it|that|this|them))?( please)?\W*$|\btable (it|that|this|them)\b"),
    ("diagram", rf"\b(mermaid|mermic|diagrams?|flow ?charts?|mind ?maps?|gantt|sequence diagram|org chart)\b|"
                rf"\b(a|as|in|into|draw|make|show) (a |the |me a )?{_W}timeline\b"),
    ("chart", rf"\b(bar|pie|line|column) (chart|graph)s?\b|\b(a|as|in|into|on) (a |the )?{_W}(chart|graph)\b|"
              r"\b(chart|graph|plot) (it|this|that|them|these|those|the (data|numbers|figures))\b|\bvisuali[sz]e\b"),
    ("checklist", r"\b(check ?lists?|to-?do lists?|task lists?|tick ?boxes?)\b"),
    ("list", r"\b(bullet(ed)?( points?| list)?|numbered list|(in|as|make|give me) a list|list (them|it|those|these) out|"
             r"step[- ]by[- ]step list)\b"),
    ("code", r"\b(code (block|snippet)|(the|some|a) (python|javascript|js|swift|sql|bash|shell) (code|script|query)|"
             r"write (me )?(a |the )?(script|function|code))\b"),
]
_ASKING = re.compile(r"\b(in|as|into|make|give|show|put|draw|write|create|present|format|display|use|want|need|turn|"
                     r"convert|lay|organi[sz]e|summari[sz]e|compare|plot|tabulate|can you|could you|please)\b", re.I)


def wants_format(text: str) -> str | None:
    """The format the user asked for in this turn, or None. Words alone ('the table is wobbly') aren't a request:
    a verb or preposition of asking must come with them."""
    t = text or ""
    if re.fullmatch(r"\W*(a |as a |in a )?tables?( (it|that|this|them))?( please)?\W*", t, re.I):
        return "table"   # v0.12.1: "Table please." / "Table it."
    if not _ASKING.search(t) or re.search(r"\b(book|reserve|reservation|restaurant)\b", t, re.I):
        return None
    for kind, pat in _FORMATS:
        if re.search(pat, t, re.I):
            if kind == "chart" and re.search(r"\b(flow ?chart|org chart)\b", t, re.I):
                return "diagram"
            return kind
    return None


_HOW = {
    "table": "a Markdown table (a header row, then |---|---|, then one row per item) inside a ```table block",
    "diagram": "a ```mermaid block (flowchart TD, timeline, mindmap, sequenceDiagram or gantt, whichever fits)",
    "chart": "a ```chart block (JSON with type, title, labels and series) or, if the numbers aren't real, a ```table",
    "checklist": "a - [ ] checklist inside a ```markdown block",
    "list": "a bulleted or numbered list inside a ```markdown block",
    "code": "a fenced code block with its language (```python and so on)",
}


_SAYS_SHOWN = re.compile(
    r"\b(i'?ve|i have|i'?ll|i will|i just|here'?s|here is|here are|below|see)\b[^.!?]{0,70}?"
    r"\b(on (the |your )?screen|in (the )?chat|tables?|diagram|flow ?chart|chart|graph|check ?list|list|mind ?map|"
    r"timeline|code)\b", re.I)


def says_shown(text: str) -> bool:
    """'I've put a table on screen', 'Here's a checklist': the reply says something is shown."""
    return bool(_SAYS_SHOWN.search(text or ""))


def has_format(text: str) -> bool:
    """The reply itself holds a block, table, checklist or list (written in the text, as typed chat does)."""
    t = text or ""
    lines = t.splitlines()
    return ("```" in t or any(line_kind(ln) for ln in lines)
            or sum(bool(re.match(r"\s*([-*•] |\d+[.)] )", ln)) for ln in lines) >= 2)


def show_nudge(kind: str | None, chat: bool) -> str:
    """The reply said a table (or diagram...) is there but wrote none: ask for the block itself, once."""
    what = _HOW.get(kind or "", "the ``` block you described (```table, ```mermaid, ```chart, ```markdown or code)")
    return ("(System note for the assistant, not from the user: you said it's " + ("here" if chat else "on screen")
            + " but wrote nothing, so the user sees nothing. Write it now as " + what + ". Only the block: no words "
            "before or after it, and don't repeat what you said.)")


def format_note(kind: str, chat: bool) -> str:
    """The per-turn note that makes the model use the asked-for format (and say only a line about it)."""
    if chat:
        return (f"\n\n(Format request: the user asked for a {kind}. Show the answer as {_HOW[kind]}, here in the chat, "
                "with one short line before it; always write the block itself. You can show tables, diagrams, charts, checklists and code here: never "
                "say you can't. If the content is from earlier in the conversation, reuse it; don't invent data.)")
    return (f"\n\n(Format request: the user asked for a {kind}. Reply with one short spoken sentence, then, in the same "
            f"reply, {_HOW[kind]}: the sentence alone shows nothing, so always write the block itself. The block is "
            "shown on screen and never read aloud, so don't read its rows, cells or steps. You can show tables, "
            "diagrams, charts, checklists and code: never say you can't. If the content is from earlier in the "
            "conversation, reuse it; don't invent data.)")


# v0.12.1: "explain in depth", "step by step", "elaborate", "tell me everything": a question that wants depth.
_DEPTH = re.compile(
    r"\b(in[- ]depth|in (more |full |great )?detail|detailed|step[- ]by[- ]step|elaborate|go deeper|(go |dig )?deeper|"
    r"break (it|this|that) down|tell me (more|everything)|everything you (can|know)|explain (it |this |that )?"
    r"(fully|thoroughly|properly|in full)|comprehensive|thorough(ly)?|full (picture|breakdown|explanation))\b", re.I)


def wants_depth(text: str) -> bool:
    return bool(_DEPTH.search(text or ""))


def depth_note() -> str:
    """The per-turn note for a spoken question that wants depth: a short spoken summary, the full answer on screen."""
    return ("\n\n(Depth request: the user wants a full, detailed answer. Speak a short summary in three to five plain "
            "sentences, then, in the same reply, write the complete answer in a ```markdown block (### headings, "
            "bullets or numbered steps, a table where it helps), as long and deep as it needs. The block is shown on "
            "screen and never read aloud, so don't read its steps or list aloud; the sentences alone are not the answer.)")
