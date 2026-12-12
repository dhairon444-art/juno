"""v0.17.1 (owner, 12 Dec 2026: "thinking log should have its thoughts, right? Not its commands").

What Juno shows while it works (the thinking pop-up) and saves in the session note's Thinking section is its
reasoning in plain words. Before, both got the raw trace: tool calls as `web_search({"query": ...})`, results as
`name: {json}`, the router's internals ("Thinker: reasoning, needs reasoning (rules, 3 ms)"), voice-detector notes,
and reasoning text still carrying model markup (`<|channel>thought`, `<tool_call>{...}</tool_call>`).

Here:
- clean_thought(): the model's reasoning with every tag, drafted tool call and JSON blob taken out.
- plain_call() / plain_result(): a tool step as one short plain line ("Searching the web for Power BI jobs").
- is_engine(): trace kinds that are engine diagnostics, not thoughts. They stay in the note, in a separate folded
  "Engine log" (for debugging), and never reach the pop-up.
"""
from __future__ import annotations

import json
import re

from orchestrator import _short, heading_for_call

# Kinds that are Juno's thinking: what it heard, reasoned, did (in plain words), found and recalled.
THOUGHT_KINDS = {"heard", "reasoning", "call", "result", "research", "sources", "memory", "assistant", "screen"}


def is_engine(kind: str) -> bool:
    """Router, detector, guard and settings notes: kept for debugging, never shown as thinking."""
    return kind not in THOUGHT_KINDS


_BLOCKS = [
    re.compile(r"<tool_call>.*?(</tool_call>|$)", re.S),           # Qwen: a call drafted inside the reasoning
    re.compile(r"<\|tool_call>.*?(<tool_call\|>|$)", re.S),        # Gemma 4
    re.compile(r"<\|tool_response>.*?(<tool_response\|>|$)", re.S),
    re.compile(r"<tool_response>.*?(</tool_response>|$)", re.S),
    re.compile(r"<function=[^>]*>.*?(</function>|$)", re.S),        # XML-style calls
    re.compile(r"```(?:json|tool_code|python)?\s*[\[{].*?(```|$)", re.S),
]
_TAGS = re.compile(r"</?think>|<\|?channel\|?>|<\|?[a-z_\"]+\|?>|<\|\"\|>|</?[a-z_]+\|?>")
_PARTIAL_TAG = re.compile(r"<[|/a-z_\"]*$")                          # a tag cut off at the end of a stream chunk
_JSON_OBJ = re.compile(r"\{\s*\"[^{}]*(\{[^{}]*\}[^{}]*)*\}")         # {"name": ..., "arguments": {...}}
_INLINE_CALL = re.compile(r"\b([a-z][a-z0-9]*_[a-z0-9_]+)\s*\(\s*\{.*?\}\s*\)", re.S)
_CALL_LINE = re.compile(r"^\s*(call:)?[a-z][a-z0-9_]*\s*[({].*[)}]\s*$")  # web_search({...}) / call:name{...}


def _cut_open(t: str) -> str:
    """Drop a call or JSON object still streaming in: from its first unclosed brace to the end."""
    depth, start = 0, -1
    for i, ch in enumerate(t):
        if ch == "{":
            if depth == 0:
                start = i
            depth += 1
        elif ch == "}" and depth:
            depth -= 1
    if depth and start >= 0:
        m = re.search(r"\b[a-z][a-z0-9_]*\s*\(\s*$|\bcall:[\w-]*$", t[:start])   # its tool name, if any
        t = t[:m.start() if m else start]
    return t


def clean_thought(text: str) -> str:
    """The model's reasoning in plain words: no tags, no drafted tool calls, no JSON."""
    t = str(text or "")
    t = re.sub(r"^\s*(<\|channel>)?\s*thought\b[ \t]*\n?", "", t)       # Gemma's channel name opens the reasoning
    for b in _BLOCKS:
        t = b.sub(" ", t)
    t = _TAGS.sub("", t)
    t = _PARTIAL_TAG.sub("", t)
    t = _cut_open(t)
    lines = []
    for line in t.split("\n"):
        s = line.strip()
        if _CALL_LINE.match(s) or (s[:1] in "{[" and s[-1:] in "}]"):
            continue
        lines.append(line.rstrip())
    t = "\n".join(lines)
    t = _INLINE_CALL.sub(lambda m: m.group(1).replace("_", " "), t)   # "call web_search({...})" -> "call web search"
    t = _JSON_OBJ.sub("", t)
    t = re.sub(r"[ \t]{2,}", " ", t)
    t = re.sub(r"\n{3,}", "\n\n", t)
    return t.strip()


def plain_call(name: str, args: dict | None) -> str:
    """One plain line for a tool step: 'Searching the web for X', never the call itself."""
    a = args if isinstance(args, dict) else {}
    q = a.get("query") or a.get("question") or a.get("queries") or ""
    if isinstance(q, list):
        q = ", ".join(str(x) for x in q[:2])
    q = _short(q, 80)
    if name == "web_search":
        return f"Searching the web for {q}" if q else "Searching the web"
    if name == "research":
        return f"Researching {q}" if q else "Researching"
    if name == "web_search_and_open":
        return f"Searching the web for {q} and opening the top results" if q else "Opening the top results"
    if name in ("search_conversations", "memory"):
        return f"Looking through past conversations for {q}" if q else "Looking through past conversations"
    line = heading_for_call(name, a)
    if line == "Working on it":
        line = "Using " + name.replace("_", " ")
    return line


def _looks_raw(s: str) -> bool:
    s = s.strip()
    return not s or s[:1] in "{[" or bool(re.search(r"\"\w+\"\s*:", s))


def plain_result(name: str, summary, ok: bool = True) -> str:
    """What a tool step gave back, in plain words; raw JSON becomes a short generic line."""
    s = clean_thought(str(summary or ""))
    if _looks_raw(s) or _looks_raw(str(summary or "")):
        return "Done" if ok else "That step didn't work"
    s = re.sub(r"\s+", " ", s)
    return s if len(s) <= 300 else s[:299].rstrip() + "…"


def plain_entry(kind: str, text: str) -> str:
    """A thinking line for the note, cleaned again in case it was recorded before this module existed."""
    if kind == "call":
        m = re.match(r"^\s*([a-z][a-z0-9_]*)\((\{.*\})\)\s*$", text or "", re.S)
        if m:
            try:
                return plain_call(m.group(1), json.loads(m.group(2)))
            except ValueError:
                return plain_call(m.group(1), {})
    if kind == "result":
        m = re.match(r"^\s*([a-z][a-z0-9_]*): (.*)$", text or "", re.S)
        if m and "_" in m.group(1):
            return plain_result(m.group(1), m.group(2))
    return clean_thought(text)
