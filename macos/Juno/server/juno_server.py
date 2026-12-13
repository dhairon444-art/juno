"""Juno's "Juno" mode server: a fast local voice pipeline.

    microphone -> energy VAD (turn taking) -> Parakeet STT -> local LLM (streamed)
               -> sentence chunks -> Kokoro TTS -> speaker

* binds to 127.0.0.1 only, all models from the local Hugging Face cache
* the reply starts playing after the first sentence while the rest is generated
* if you start talking while Juno speaks, playback stops and Juno listens
* both sides of the conversation are saved to the Obsidian vault

WebSocket protocol:
  client -> server  0x01 + int16 PCM @ 24 kHz      microphone
                    text JSON {"type":"end_turn"}  manual "Done talking"
  server -> client  0x00                           ready
                    0x01 + int16 PCM @ 24 kHz      Juno's voice
                    0x02 + utf-8                   Juno's text (per spoken sentence)
                    0x03 + utf-8                   error
                    0x05 + utf-8                   your transcribed turn
                    0x06                           stop playback now (barge-in)
                    0x07 + utf-8                   state: listening|hearing|thinking|checking|working|speaking
                    0x09 + JSON                    UI event: tool start/end, confirm card, sources, saved file
  client -> server  text JSON {"type":"confirm","answer":"yes"|"no"}  tapped Confirm / Cancel
                    text JSON {"type":"say","text":"..."}            a typed turn
                    text JSON {"type":"show_thinking","on":true}     keep the Thinking section in the note
                    text JSON {"type":"mic_muted","on":true}         drop the turn being heard
                    text JSON {"type":"voice_muted","on":true}       captions only, no speech
"""

from __future__ import annotations

import argparse
import asyncio
import json
import os
import queue
import re
import socket
import sys
import threading
import time
from pathlib import Path
from urllib.parse import urlparse

# Keep imports from adding unsigned __pycache__ files inside the signed app bundle.
sys.dont_write_bytecode = True

from juno_common import SessionRecorder, call_app_tool, caches_dir, emit, ensure_vault, env, support_dir as _support_dir, watch_parent, write_index
from memory import (Memory, add_review_to_note, add_summary_to_note, build_summary_prompt, merge_profile, parse_json_object,
                    transcript_of)
from recap import build_recap_prompt, write_recap
from conversation_map import backlog as map_backlog, build_prompt as build_map_prompt, known_subjects as map_subjects, write_extra as write_map_extra
from web_tools import Connectivity, WebSession, has_figures
from vision import Vision
from research import Researcher, search as web_search_backend
from vad import FRAME, TurnDetector, use_silero
from screen_text import ScreenSplitter, depth_note, format_note, has_format, says_shown, show_nudge, wants_depth, wants_format
from talker_cache import snap as tc_snap, trim as tc_trim
from brief import Brief, CloudAnalyst, NEW_TOPIC_NOTE, is_new_topic, local_steps, talker_note
from speech_text import EOS_EARLY_MS, EOS_HESITANT_MS, EOS_MIN_MS, Pacer, gate, paced as _paced, sounds_unfinished, speakable
import assistant as asst
# Things worth capturing (only then the extraction step runs; plain chat costs nothing extra).
CAPTURE = re.compile(r"\b(remind me|reminder|to-?do|need to|have to|got to|gotta|must|don't forget|dont forget|buy|pick up|"
                     r"call|email|text|book|schedule|appointment|meeting|deadline|due|pay|renew|idea:|an idea|note that|"
                     r"remember to|follow up|add .{1,40} to (?:my )?(?:list|calendar|reminders|shopping)|brain ?dump)\b", re.I)
# These are commands for the assistant itself, not things to file.
NOT_FILING = re.compile(r"^\W*(please |juno,? |can you |could you )*(open|close|quit|launch|search|look up|google|play|pause|"
                        r"skip|mute|unmute|switch|watch|email|message|text|send|run|read|summari[sz]e|show|stop|"
                        r"speak|talk|new topic|start over)\b", re.I)
from orchestrator import (classify as orch_classify, TalkerClassifier, override_only, heading_for_call, heading_for_result,
                          thought_headings, web_ack, web_query, wants_comparison, wants_figures)
from thinking_log import clean_thought, is_engine, plain_call, plain_result
from juno_tools import (net_denial, NET_NUDGE, parse_speed, wants_heavy, route_brain, top_n_rewrite, read_url_request, match_choice, spoken_choice, refusal_phrase, claims_source, SOURCE_NUDGE, claims_private, PRIVATE_NUDGE, ACT_ASK, ACT_NUDGE, announces_plan, factcheck_decision, topic_words, merge_calls, open_targets, OPEN_ASK, MULTI_OPEN, VISION_TOOLS, WEB_TOOLS, NEEDS_CONFIRMATION, ON_HOLD, TOOL_GUIDE, TOOL_NAMES, TOOLS, classify_reply,
                        describe, parse_tool_calls, announces_action, claims_action, NUDGE, HONEST,
                        looks_like_tool_text, asks_choice_in_speech, CHOICE_NUDGE, is_writing_request, strip_internal,
                        ACTION_TOOLS)

# Juno has one assistant (no personalities). Its name is one setting (--name / the app's Assistant name),
# used in the prompt, captions and the vault. The short part is what every brain sees; the thinker also gets
# ASSISTANT_DEEP (with the format guide) in its cached system prompt.
ASSISTANT_NAME = {"v": "Juno"}


def assistant_persona(name: str) -> str:
    return (
        f"You are {name}, the owner's personal assistant on their Mac. You track their day and habits, capture and file "
        "what they tell you, and think with them.\n"
        "Be critical and honest: weigh the evidence and say plainly when they're wrong and why. Never flatter, never agree "
        "just to please. When it's relevant, give your own view, clearly labelled ('My take: ...'), with the reason.\n"
        "For facts that matter, use the best sources (official or primary, peer-reviewed, reputable outlets; never content "
        "farms), cite them, and say how sure you are.\n"
        "When asked to help them understand something, explain why step by step.\n"
        "You may speak up on your own when it's genuinely useful, but never slow them down: don't interrupt while they're "
        "talking, typing or in the middle of something; keep remarks to one or two sentences; never repeat a nudge. No "
        "filler, no 'anything else?'. Ask a short question only when something is unclear or high-stakes.\n"
        "When they share thoughts or feelings, take them in and respond like a thoughtful assistant: briefly, warmly, no "
        "lecturing, no therapy talk."
    )


ASSISTANT_DEEP = (
    "HOW TO THINK (harder questions): start from the owner's actual situation; separate facts from guesses; name the "
    "strongest argument against what they believe before agreeing or disagreeing; when you disagree, say so in the first "
    "sentence and give the reason; end with a clear recommendation they can act on ('My take: ...'). Prefer primary "
    "sources (government, official docs, studies) and reputable outlets; say when sources disagree or are thin; state "
    "confidence (high / fairly / low). When teaching, go one step at a time and check the key idea in one line."
)


def set_assistant_name(name: str) -> None:
    """One setting for the name: the prompts, tool descriptions and vault text that say "Juno" follow it."""
    global DEFAULT_PERSONA
    name = (name or "Juno").strip()[:24] or "Juno"
    ASSISTANT_NAME["v"] = name
    DEFAULT_PERSONA = assistant_persona(name)
    if name == "Juno":
        return
    import juno_tools as at_, memory as mem_, assistant as as_, juno_common as ac_
    pat = re.compile(r"\bJuno\b")
    for mod in (at_, mem_, as_, ac_, sys.modules[__name__]):
        for k, v in list(vars(mod).items()):
            if k.isupper() and isinstance(v, str) and "Juno" in v:
                setattr(mod, k, pat.sub(name, v))
    for t in at_.TOOLS:
        t["function"]["description"] = pat.sub(name, t["function"]["description"])
    for k in ("TOOL_GUIDE", "SPOKEN_STYLE", "CHAT_STYLE", "DISPLAY_RULES", "ANSWER_FIRST", "ACT_NUDGE", "NUDGE", "HONEST"):
        if hasattr(at_, k) and k in globals():
            globals()[k] = getattr(at_, k) if k in vars(at_) else globals()[k]


def _default_persona() -> str:
    return assistant_persona(ASSISTANT_NAME["v"])


DEFAULT_PERSONA = _default_persona()
# Always appended: the reply is spoken, not read.
# v0.10.3: end the turn after ~0.35-0.45 s of quiet when what was said sounds finished (JUNO_EOS_ADAPT=0: the fixed wait).
EOS_ADAPT = os.environ.get("JUNO_EOS_ADAPT", "1") != "0"
FIRST_INTERVAL = float(os.environ.get("JUNO_FIRST_INTERVAL", "0.25"))
# v0.19.1: warm the voice when you start talking after it has been quiet this long (0 turns the warm-up off).
VOICE_WARM_AFTER_S = float(os.environ.get("JUNO_VOICE_WARM_AFTER_S", "10")) or float("inf")
SPOKEN_STYLE = (
    "VOICE FORMAT: you are heard through a voice interface, not read. Reply in spoken English sentences: no "
    "markdown, no bullet points or numbered lists, no headings, no emojis, no URLs (except inside screen blocks "
    "described below). Spell out symbols and abbreviations as you would say them. The user's words come from "
    "speech recognition and may contain small mistakes; infer what they meant. You DO hear the user: the Mac's "
    "microphone and on-device speech recognition turn their voice into the text you get, so if they ask whether you "
    "can hear them, say yes (and if their words came through garbled, say which part was unclear). Talk to them as "
    "'you', never 'the user'. Keep it a back-and-forth; your "
    "personality sets your tone. Spoken replies are short by default: lead with the answer in a short first sentence, "
    "then one or two more (about 50 words in all). When they ask you to explain, go deeper, go into detail or tell them "
    "more, or the question really needs depth, give the full answer: speak a short summary (three to five short "
    "sentences) and put the complete, detailed answer on screen in a ```markdown block (### headings, bullets, a "
    "table where it helps), as long as it needs to be. Put long detail (steps, lists, comparisons, figures) on screen "
    "in a block and say one line about it, instead of reading it all out. These spoken rules are for your words only: the "
    "screen blocks below can hold tables, diagrams, charts, checklists and code, and the 'about 50 words' limit "
    "doesn't apply to them."
)
CHAT_STYLE = (
    "CHAT FORMAT: this is typed chat, read on screen. Use whatever format shows the answer best, freely: short "
    "paragraphs, lists, **bold** key terms, ### headings for longer answers, tables for comparisons, - [ ] task lists "
    "for plans, > [!TIP] / > [!WARNING] / > [!SUMMARY] callouts, ```mermaid diagrams for processes, timelines and "
    "concept maps, ```chart for numbers, ```cards for quick facts, $maths$, and ```lang code. Small talk stays plain. "
    "Everything here renders, tables and diagrams included: when the user asks for a table, chart, diagram, list or "
    "checklist, give exactly that; never say you can't show one. No emojis."
)
DISPLAY_RULES = (
    "SCREEN: the user also sees your reply on screen. When a format expresses the answer or data better than speech, "
    "use it freely, in fenced blocks that are shown and never spoken: ```table (a Markdown table) for comparisons, "
    "```mermaid (flowchart TD, sequenceDiagram, timeline, mindmap, gantt, pie) for processes, timelines and concepts, "
    "```chart for numbers, ```cards for quick facts, ```links for real links from tools, ```math or ```code. Casual "
    "chat, opinions and single facts stay plain speech. Outside the blocks, speak a one or two sentence summary and say "
    "it's on screen, then write the block itself in the same reply, for example:\n"
    "The Pixel is the cheapest of the three; the table is on screen.\n```table\n| Phone | Price |\n|---|---|\n"
    "| Pixel 10 | $999 |\n| iPhone 17 | $1,099 |\n```\nSaying it's on screen without the block shows nothing. "
    "Never read a block aloud. "
    "Lists and checklists for the screen go in a ```markdown block. When the user asks for a table, chart, diagram, "
    "list, checklist or code (typed or spoken, 'in a table', 'tabular format', 'in the chat'), always give it in a "
    "block, even for a few rows, and even to reformat something you said earlier; never say you can't show it."
)

# The thinker writes the richer answers: the full format guide lives in its (cached) system prompt.
FORMAT_GUIDE = (
    "FORMATS (choose the best per answer; several in one answer is fine): comparisons -> a Markdown table "
    "(| A | B |, a header row, then |---|---|); steps or a process -> a numbered list or ```mermaid flowchart TD; "
    "a timeline -> ```mermaid timeline; how parts relate -> ```mermaid mindmap or flowchart; a schedule -> ```mermaid "
    "gantt; shares of a whole -> ```mermaid pie or a pie chart; numbers over time or by category -> ```chart; quick "
    "facts or options side by side -> ```cards; a plan -> - [ ] task list; caveats -> > [!WARNING]; the bottom line -> "
    "> [!SUMMARY]; long extras -> <details><summary>Title</summary> ... </details>; maths -> $x^2$ inline or $$...$$; "
    "code -> ```python and so on. "
    "MERMAID: start with the diagram type; node ids are plain words (A, B, step1); put labels with brackets, commas, "
    "colons or quotes in double quotes: A[\"Start (now)\"]; arrows --> with optional |label|; no styling lines. "
    "CHART is JSON: {\"type\": \"bar\"|\"line\"|\"pie\"|\"scatter\", \"title\": \"...\", \"labels\": [...], "
    "\"series\": {\"Name\": [numbers...]}, \"xLabel\": \"...\", \"yLabel\": \"...\"}. CARDS is JSON: "
    "[{\"title\": \"...\", \"items\": {\"Key\": \"value\"}, \"best\": true}] (best marks the recommended one). "
    "Only real numbers and facts; never invent data to fill a chart."
)

# Applies to every personality (the personality text comes first, this follows it).
ANSWER_FIRST = (
    "Answer the question the user actually asked, first and directly, in the terms they asked it. For "
    "topics like astrology, tarot, religion, fiction, games or hypotheticals, give the answer within "
    "that frame (for example the traditional astrological reading), then add at most one short honest "
    "note if it matters, such as 'that's the traditional reading; there's no scientific evidence for "
    "it'. Never lecture, moralise or refuse to engage with an ordinary adult topic. Correcting a false "
    "factual claim still comes first when the user states one as fact."
)
# Juno's four voices (v0.10.1; Kokoro is gone): Breeze TTS 2 woman (default) and man, Ming Emma and James.
VOICES = ["breeze:female", "breeze:male", "ming:US_Emma", "ming:US_James"]


def _catalog_voices() -> set[str]:
    """Every Kokoro voice in voices.json that can speak here (Japanese and Mandarin need extra packages)."""
    for p_ in (Path(__file__).resolve().parent.parent / "voices.json",
               Path(__file__).resolve().parent.parent / "Resources" / "voices.json"):
        try:
            return {v["id"] for v in json.loads(p_.read_text())["voices"] if not v.get("needs_pack")}
        except Exception:
            continue
    return set()


# v0.8: Juno speaks with Breeze TTS 2 or Ming 3.0 only (voice packs); Kokoro is no longer offered or loaded.
ALL_VOICES: set[str] = set()


PACKS_BOX: dict = {"packs": None}   # set in main(): voice packs (MeloTTS, Soprano, clones)


def voice_ok(v: str) -> bool:
    return v in ALL_VOICES or bool(PACKS_BOX["packs"] and PACKS_BOX["packs"].valid(v))
PREVIEW_TEXT = "Hi, I'm Juno. This is how I sound."   # v0.10.1: a short sample

MIC_RATE = 24000
STT_RATE = 16000
TTS_RATE = 24000


SYCOPHANTIC_OPENER = re.compile(
    r"^\W*((you'?re (absolutely |totally |completely |so )?right|you are (absolutely )?right)( to (question|ask about|challenge|wonder about) (that|this|it))?|great question|"
    r"good question|what a great (question|point)|good point|great point|excellent (question|point))[\s,.!:;\u2014-]*",
    re.I)
_EMOJI = re.compile("[\U0001F000-\U0001FAFF☀-➿️‍]+")


FRENCH_VOICE = "ff_siwis"
_FR = set("""le la les un une des je tu il elle nous vous ils elles est et ou de du que qui pas ne pour avec ce
c'est cest bonjour merci oui non très tres au aux sur dans mais mon ma mes ton ta ça ca être etre suis es sommes
êtes sont ai as avons avez ont voudrais veux peux s'il plaît plait comment allez bien très aussi où quand pourquoi""".split())
_EN = set("""the a an and or of to is are was you i we they it this that with for in on not do does what how
repeat after me say try again good great now let's lets means word""".split())


WEB_SEARCHY = {"web_search", "research", "web_search_and_open", "read_page"}


def is_french(text: str) -> bool:
    """Speak this sentence with the French voice? Counts French vs English function words and accents."""
    words = re.findall(r"[a-zà-ÿ']+", text.lower())
    fr = sum(w in _FR for w in words) + 2 * len(re.findall(r"[àâçéèêëîïôûùüÿœ]", text.lower()))
    en = sum(w in _EN for w in words)
    return fr > en and fr >= 2


def model_name(repo: str) -> str:
    """'mlx-community/Qwen3-4B-Instruct-2507-4bit' -> 'Qwen3 4B Instruct 2507 (4-bit)'."""
    n = repo.split("/")[-1]
    q = re.search(r"-(\d)bit$", n)
    n = re.sub(r"-\dbit$", "", n).replace("-", " ")
    n = re.sub(r"^gemma 4 26B A4B it heretic$", "Gemma 4 26B Heretic", n, flags=re.I)
    n = re.sub(r"^gemma\b", "Gemma", n)
    return n + (f" ({q.group(1)}-bit)" if q else "")


def to_ascii_quotes(s: str) -> str:
    s = re.sub(r"\s*[—–]\s*", ", ", s)
    s = _EMOJI.sub("", s)
    return (s.replace("’", "'").replace("‘", "'").replace("“", '"')
             .replace("”", '"'))


THINK_OPEN = ("<think>", "<|channel>thought")
THINK_CLOSE = ("</think>", "<channel|>")


# Tools that read the owner's own calendar, reminders, mail, messages or files: after one runs, a reply may state them.
PRIVATE_READS = {"calendar_events", "reminder_lists", "list_reminders", "search_conversations", "read_conversation",
                 "find_files", "read_file", "read_browser_tabs", "mail_unread", "messages_unread"}
DISPLAY_KINDS = ("table", "mermaid", "links", "code", "markdown", "chart", "cards", "kv", "math")


def fix_mermaid(src: str) -> str:
    """Common slips that stop Mermaid from drawing: labels with brackets, commas, colons or quotes inside
    [...] / (...) / {...} get quoted; smart quotes and stray backticks go."""
    s = src.replace("\u201c", '"').replace("\u201d", '"').replace("\u2018", "'").replace("\u2019", "'").replace("`", "")
    if not re.match(r"\s*(flowchart|graph)\b", s):
        return s

    def q(m: re.Match) -> str:
        node, open_, label, close = m.group(1), m.group(2), m.group(3), m.group(4)
        if label.startswith('"') or not re.search(r"[(),:;#&<>\[\]{}|/]", label):
            return m.group(0)
        return f'{node}{open_}"{label.replace(chr(34), chr(39))}"{close}'
    return re.sub(r"(\b[A-Za-z][\w-]*)(\[|\(|\{)([^\[\](){}\n]*(?:\([^\n]*?\))?[^\[\](){}\n]*)(\]|\)|\})", q, s)


def extract_blocks(text: str) -> tuple[str, list[tuple[str, str]]]:
    """Split a reply into what is spoken and what is shown: fenced blocks (```table, ```mermaid,
    ```links, ```code) and bare Markdown tables go to the screen and are never spoken."""
    blocks: list[tuple[str, str]] = []

    def take(m: re.Match) -> str:
        kind = (m.group(1) or "markdown").strip().lower()   # the fence's own tag (python, chart...) is kept
        blocks.append((kind, m.group(2).strip("\n")))
        return " "
    spoken = re.sub(r"```([a-zA-Z]*)[ \t]*\n?(.*?)```", take, text, flags=re.S)
    spoken = re.sub(r"```.*$", " ", spoken, flags=re.S)  # an unfinished block is never spoken
    table = [ln for ln in spoken.splitlines() if ln.strip().startswith("|")]
    if len(table) >= 2:
        blocks.append(("table", "\n".join(table)))
        spoken = "\n".join(ln for ln in spoken.splitlines() if not ln.strip().startswith("|"))
    return spoken, blocks


def clean_for_speech(s: str) -> str:
    s = extract_blocks(s)[0]
    s = re.sub(r"<think>.*?</think>", "", s, flags=re.S)
    s = re.sub(r"<\|channel>.*?<channel\|>", "", s, flags=re.S)
    s = re.sub(r"<\|?[a-z_\"]+\|?>", " ", s)  # any leftover special-token text such as <turn|>
    s = re.sub(r"[*_#`>|]+", "", s)
    s = re.sub(r"^\s*[-•]\s+", "", s, flags=re.M)
    s = re.sub(r"\s+", " ", s)
    return speakable(to_ascii_quotes(s).strip())


def paced(segments, chunk: str, rate: int = TTS_RATE):
    """One chunk's audio streamed seamlessly, padding cut at the ends, a pause after (speech_text.paced)."""
    return _paced(segments, chunk, rate)


_SENT_END = re.compile(r"([.!?]+[\"')\]]?)(\s+|$)")


def pop_sentence(buf: str, first: bool) -> tuple[str | None, str]:
    """Return (chunk, rest) once `buf` holds a complete sentence worth speaking."""
    # After the first clause, speak a sentence or two at a time: the voice carries its intonation across
    # them instead of resetting every few words. Synthesis runs ~20x faster than playback, so this adds no wait.
    min_len = 4 if first else 90
    if first:
        # Start speaking as early as possible: a clause ending in a comma is enough.
        m = re.search(r"[,;:]\s", buf[8:])
        if m and not _SENT_END.search(buf[: 8 + m.end()]):
            cut = 8 + m.end()
            return buf[:cut].strip(), buf[cut:]
    for m in _SENT_END.finditer(buf):
        if m.end() >= min_len and m.group(2):
            nxt = buf[m.end():m.end() + 1]
            if not nxt or nxt.islower():
                continue   # "e.g. the", "Dr. who": not a sentence end (or the next word hasn't arrived yet)
            return buf[: m.end()].strip(), buf[m.end():]
    # Very long run-on with no full stop yet: break at a comma so speech can start.
    if len(buf) > (90 if first else 160):
        cut = buf.rfind(", ", 0, len(buf) - 1)
        if cut > 30:
            return buf[: cut + 1].strip(), buf[cut + 2:]
    return None, buf


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--vault", required=True)
    p.add_argument("--ui-dir", required=True)
    p.add_argument("--parent-pid", type=int)
    p.add_argument("--port", type=int, default=0)
    p.add_argument("--llm", default="mlx-community/Qwen3-4B-Instruct-2507-4bit")
    p.add_argument("--stt", default="mlx-community/parakeet-tdt-0.6b-v2")
    p.add_argument("--chat", action="store_true", help="typed Chat mode: no speech recognition, voice only for Read aloud")
    p.add_argument("--tts", default="mlx-community/Kokoro-82M-bf16")
    p.add_argument("--voice", default="breeze:female")
    p.add_argument("--text-prompt", default="", help="extra role text (empty: the assistant prompt for --name)")
    # v0.12.1: 450 -> 1600. At 450 a spoken lead plus a table or a detailed answer was cut off (the owner's replies
    # stopped at exactly 450 tokens); the prompt still keeps simple answers short, and the cap never delays first words.
    p.add_argument("--max-tokens", type=int, default=int(os.environ.get("JUNO_MAX_TOKENS") or 1600))
    p.add_argument("--think-budget", type=int, default=256, help="max reasoning tokens when Think first is on")
    p.add_argument("--no-tools", dest="tools", action="store_false", help="conversation only")
    p.add_argument("--draft", default="", help="draft model for speculative decoding, e.g. mlx-community/Qwen3-0.6B-4bit")
    p.add_argument("--tools-format", default="template", choices=["template", "compact", "nowrap"],
                   help="how the inlined tool schema is written (compact saves ~880 tokens)")
    p.add_argument("--persona-first", dest="persona_last", action="store_false",
                   help="old prompt layout (persona before the tool schema): slower personality switches")
    p.add_argument("--temp", type=float, default=0.7)
    p.add_argument("--name", default="Juno", help="the assistant's name (one setting: prompt, captions, vault)")
    p.add_argument("--thinker", default="", help="Talker + Thinker: a stronger brain for turns that need reasoning")
    p.add_argument("--thinker-draft", default="", help="draft model for the thinker (speculative decoding)")
    p.add_argument("--heavy", default="", help="heavy brain for deep tasks: cloud:anthropic:<model> or cloud:google:<model> "
                   "(the key comes from JUNO_CLOUD_KEY_ANTHROPIC / JUNO_CLOUD_KEY_GOOGLE); Juno asks before each use")
    p.add_argument("--cloud-context", action="store_true", help="the owner allowed sending the profile and recalled notes")
    p.add_argument("--route", default="auto", choices=["auto", "talker", "thinker", "heavy"],
                   help="which brain answers when a thinker is loaded (auto: by the request)")
    # v0.18 (owner's idea, 12 Dec 2026): the talker answers every turn and speaks from an analyst's running brief.
    p.add_argument("--conversation", default=os.environ.get("JUNO_CONVERSATION") or "brief", choices=["brief", "classic"],
                   help="brief: the talker answers every turn from the analyst's notes (hard requests become an announced "
                        "cloud task); classic: per-turn talker/thinker routing (v0.10-v0.17)")
    p.add_argument("--analyst", default="", help="who writes the conversation notes: cloud:anthropic:<model> or "
                   "cloud:google:<model> (key from JUNO_ANALYST_KEY_ANTHROPIC / _GOOGLE), or empty for the talker on the Mac")
    p.add_argument("--silence-ms", type=int, default=600, help="pause that ends your turn")
    p.add_argument("--vad-margin-db", type=float, default=14.0, help="speech must be this far above the noise floor")
    p.add_argument("--vad-floor-db", type=float, default=-48.0, help="and above this absolute level")
    p.add_argument("--noise-mode", default="music", choices=["standard", "music", "headphones"],
                   help="turn detection: music-tolerant by default (Settings > Voice)")
    p.add_argument("--interrupt-sensitivity", type=float, default=0.5, help="0 (rarely interrupts) .. 1 (quick)")
    args = p.parse_args()
    set_assistant_name(args.name)

    watch_parent(args.parent_pid)
    vault = Path(args.vault)
    ensure_vault(vault)

    emit("PROGRESS", "0.02|Starting the engine|3")
    emit("STATUS", "Starting MLX")
    import aiohttp
    from aiohttp import web
    import mlx.core as mx
    import numpy as np
    from scipy.signal import resample_poly

    def cached(repo: str) -> str:
        from huggingface_hub import snapshot_download
        return snapshot_download(repo, local_files_only=True)

    try:
        for k in ("stt", "llm"):  # presence check only; loaders resolve repo ids offline (no Kokoro any more)
            cached(getattr(args, k))
    except Exception as exc:
        emit("ERROR", f"Juno's models are missing from the local cache: {exc}")
        sys.exit(2)

    t0 = time.time()
    emit("PROGRESS", "0.06|Loading speech recognition|4")
    emit("STATUS", "Loading speech recognition (Parakeet)")
    from mlx_audio.stt.utils import load as _load_stt

    def load_stt(repo: str):
        """Parakeet ships in fp32; bf16 halves it (2.5 -> 1.2 GB) with the same word error rate on Juno's
        68 voice samples (3.7% vs 4.0%, 8 Dec 2026). JUNO_STT_FP32=1 keeps fp32."""
        m_ = _load_stt(repo)
        if env("STT_FP32") != "1":
            m_.set_dtype(mx.bfloat16)
            mx.eval(m_.parameters())
        return m_
    # Chat mode keeps RAM for a bigger brain: no speech recognition, and the voice loads only for Read aloud.
    speech = {"stt": None if args.chat else load_stt(args.stt), "id": "" if args.chat else args.stt}
    if not args.chat:
        # Music-tolerant barge-in: Silero VAD on the CPU if onnxruntime is installed, numpy features otherwise.
        _here = Path(__file__).resolve().parent.parent
        _vad_model = next((p_ for p_ in (_here / "models" / "silero_vad.onnx", _here / "Resources" / "models" / "silero_vad.onnx")
                           if p_.exists()), _here / "models" / "silero_vad.onnx")
        emit("STATUS", "Speech detector: " + ("Silero VAD (CPU)" if use_silero(str(_vad_model)) else "built-in (numpy)"))
    emit("PROGRESS", "0.14|Loading the voice|2")
    from mlx_audio.tts.utils import load_model as load_tts
    tts = None   # Kokoro is not loaded any more: the chosen Breeze or Ming voice loads after the brain (prime)
    emit("PROGRESS", f"0.20|Loading the language model|{8 if 'Instruct-2507' in args.llm else 14}")
    emit("STATUS", f"Loading language model ({args.llm.split('/')[-1]})")
    from mlx_lm import load as load_lm, stream_generate
    from mlx_lm.models.cache import make_prompt_cache, trim_prompt_cache
    from mlx_lm.sample_utils import make_sampler

    def report_model_memory(repo: str, *models) -> None:
        """v0.16: each model's real weight memory as loaded (the bytes of its parameters), for the Model panel."""
        try:
            from mlx.utils import tree_flatten
            gb_ = sum(v_.nbytes for m_ in models if m_ is not None for _, v_ in tree_flatten(m_.parameters())) / 1e9
            emit("MODELMEM", f"{repo}|{gb_:.2f}")
        except Exception as exc:
            emit("STATUS", f"model memory not measured: {exc}")
    lm, tokenizer = load_lm(args.llm)
    report_model_memory(args.llm, lm)
    # Speculative decoding (Deeper brain): a small model from the same family drafts a few tokens that
    # the main model checks in one pass. Same tokenizer required; the prompt cache covers both models.
    draft = None
    if args.draft:
        try:
            draft, _ = load_lm(args.draft)
            emit("STATUS", f"Draft model for speculative decoding: {args.draft.split('/')[-1]}")
        except Exception as exc:
            emit("STATUS", f"Draft model not used: {exc}")

    # Orchestrator: route each request to a specialist "lens" (bge-small on the CPU, ~3 ms).
    router, specialists = None, {}
    _res = Path(__file__).resolve().parent.parent
    try:
        from router import Router
        _rdir = next(p_ for p_ in (_res / "models" / "bge-small", _res / "Resources" / "models" / "bge-small")
                     if (p_ / "model_quantized.onnx").exists())
        _prof = next(p_ for p_ in (_res / "professionals.json", _res / "Resources" / "professionals.json") if p_.exists())
        specialists = {p_["id"]: p_ for p_ in json.loads(_prof.read_text())["items"]
                       if p_["id"] not in ("analyst", "freespirit", "sparring")}
        router = Router(str(_rdir))
        router.set_specialists(list(specialists.values()))
        emit("STATUS", f"Orchestrator: {len(specialists)} specialists indexed")
    except Exception as exc:
        emit("STATUS", f"Orchestrator off: {exc}")

    def new_cache():
        return make_prompt_cache(lm) + (make_prompt_cache(draft) if draft is not None else [])

    emit("PROGRESS", "0.40|Warming up|4")
    emit("STATUS", f"Warming up (loaded in {time.time() - t0:.0f}s)")
    tw = time.time()
    rng = np.random.default_rng(0)
    if not args.chat:
        for secs in (1.0, 2.5, 4.0):  # realistic shapes so real turns don't pay kernel compile
            speech["stt"].generate(mx.array((rng.standard_normal(int(STT_RATE * secs)) * 0.05).astype(np.float32)))
        emit("STATUS", f"Warm-up: speech recognition {time.time() - tw:.1f}s")
        # The voice (Breeze or Ming) loads and warms itself after the brain; Kokoro isn't used any more.
    tw = time.time()
    for _ in stream_generate(lm, tokenizer, "Hello", max_tokens=2):
        pass
    emit("STATUS", f"Warm-up: language model {time.time() - tw:.1f}s")
    # MLX keeps freed GPU buffers for reuse; uncapped, that held ~1.4 GB extra on a 24 GB Mac (v0.8).
    # JUNO_MLX_CACHE_GB changes the cap (0 frees buffers at once).
    try:
        mx.set_cache_limit(int(float(env("MLX_CACHE_GB") or 0.5) * 1e9))
    except Exception as exc:
        emit("STATUS", f"MLX cache cap not set: {exc}")
    mx.clear_cache()
    emit("STATUS", f"Models loaded in {time.time() - t0:.0f}s")
    emit("MEMORY", f"active={mx.get_active_memory() / 1e9:.2f}GB peak={mx.get_peak_memory() / 1e9:.2f}GB")

    model_ids = args.llm if args.chat else f"{args.llm} + {args.stt} + {args.tts} ({args.voice})"
    voice_box = {"tts": tts}

    def ensure_tts():
        """Chat mode: the voice loads on first Read aloud (GPU thread)."""
        if voice_box["tts"] is None:
            voice_box["tts"] = load_tts(args.tts)
        return voice_box["tts"]
    # Hybrid reasoning models (Qwen3 8B/14B/30B, Gemma 4) accept enable_thinking; the 2507 Instruct models don't.
    _tpl = getattr(tokenizer, "chat_template", "") or ""
    can_think = ("<think>" in _tpl or "enable_thinking" in _tpl) and "Instruct-2507" not in args.llm
    TOOL_START = getattr(tokenizer, "tool_call_start", None) or "<tool_call>"

    memory = Memory(vault)
    support_dir = _support_dir()   # tests use their own
    asst_mem = asst.AssistantMemory(support_dir / "assistant.json")
    from day import Day, feeling as feeling_in
    day_box = Day(support_dir, vault, ASSISTANT_NAME["v"])
    # Speech speed (0.5-2x), set by voice ("speak faster", "speed 1.5"); remembered between launches.
    from voice_packs import PACK_GB, PackVoices, available_gb, pack_of, swap_used_gb
    FALLBACK_VOICE = "ming:US_Emma"   # when Breeze can't load or memory is tight (owner, 8 Dec)
    packs = PackVoices(_support_dir(), emit)
    pacer = Pacer()   # learns each voice's speed; a slow voice waits between sentences, not inside them
    PACKS_BOX["packs"] = packs
    if not args.chat and pack_of(args.voice):
        # The voice loads with the brain at startup (no Kokoro any more), so the first reply doesn't wait for it.
        emit("STATUS", f"Loading voice ({args.voice})")
        try:
            packs.ensure(args.voice if packs.valid(args.voice) else "breeze:female")
        except Exception as exc:
            emit("ERROR", f"voice {args.voice} didn't load ({exc}); trying Ming Emma")
            try:
                packs.ensure("ming:US_Emma")
            except Exception as exc2:
                emit("ERROR", f"Ming Emma didn't load either: {exc2}")

    # v0.9.2: keep the talker, speech recognition and the voice resident. mlx_lm wires memory only while
    # it generates, so between turns macOS could compress or swap the weights out; on 8 Dec 2026 (22 of
    # 23.5 GB swap in use) the first reply after a quiet spell ran at 1.4 tokens/s with 4.6 s of speech
    # recognition. The limit covers what is loaded now (not the thinker, which comes and goes) and is
    # capped at 45% of the Mac's memory. JUNO_WIRED_GB sets it; 0 turns it off.
    wired_box = {"gb": 0.0, "exclude_gb": 0.0}

    def keep_resident(quiet: bool = False) -> None:
        """v0.19.1: re-applied after each reply and when the thinker loads or unloads (the talker's caches grow over a
        talk, and a limit set once at start left the voice's later buffers unwired). The thinker is never counted."""
        try:
            want = env("WIRED_GB")
            gb = (float(want) if want not in (None, "")
                  else mx.get_active_memory() / 1e9 - wired_box["exclude_gb"] + 0.5)
            info = mx.device_info()
            gb = max(0.0, min(gb, 0.45 * info["memory_size"] / 1e9, info["max_recommended_working_set_size"] / 1e9))
            if quiet and abs(gb - wired_box["gb"]) < 0.25:
                return   # no real change: leave the residency set alone
            mx.set_wired_limit(int(gb * 1e9))
            wired_box["gb"] = gb
            emit("MEMORY", f"kept resident: {gb:.1f} GB (talker, speech recognition, voice)" if gb else "memory wiring off")
        except Exception as exc:
            emit("STATUS", f"memory wiring not set: {exc}")

    if not args.chat:
        keep_resident()

    def tts_pcm(text_: str, v_: str, speed_: float = 1.0):
        """Float32 audio at 24 kHz for one sentence from the voice pack (GPU thread). Breeze failing mid-reply falls
        back to Ming Emma for that sentence, so Juno doesn't go silent."""
        if not pack_of(v_):   # an old Kokoro voice id: Kokoro is never loaded any more
            v_ = FALLBACK_VOICE
        if pack_of(v_):
            try:
                yield from packs.generate(v_, text_, speed_)
                return
            except Exception as exc:
                if v_ == FALLBACK_VOICE:
                    emit("ERROR", f"voice {v_} failed ({exc}); this sentence as captions only")
                    return
                emit("ERROR", f"voice pack {v_} failed ({exc}); this sentence in {FALLBACK_VOICE}")
                packs.fallbacks += 1
                yield from tts_pcm(text_, FALLBACK_VOICE, speed_)
                return
        for r_ in ensure_tts().generate(text_, voice=v_, lang_code=v_[0], speed=speed_):
            yield np.array(r_.audio).reshape(-1)

    speed_file = _support_dir() / "speech.json"
    try:
        speed_box = {"v": max(0.5, min(2.0, float(json.loads(speed_file.read_text()).get("speed", 1.0))))}
    except Exception:
        speed_box = {"v": 1.0}
    net = Connectivity()
    vision = None  # created after the GPU worker exists

    def transcribe_file(wav_path: str) -> list:
        """Local Parakeet transcription of a temporary audio file (runs on the GPU thread)."""
        import wave as wavemod

        with wavemod.open(wav_path) as w:
            a = np.frombuffer(w.readframes(w.getnframes()), "<i2").astype(np.float32) / 32768.0
        res = speech["stt"].generate(mx.array(a), chunk_duration=120.0, overlap_duration=5.0)
        return [(float(s.start), s.text.strip()) for s in getattr(res, "sentences", []) if s.text.strip()]

    MULTILINGUAL_STT = "mlx-community/parakeet-tdt-0.6b-v3"

    def use_stt(repo: str) -> None:
        """Swap the speech recogniser (GPU thread). Language personalities use the multilingual
        Parakeet v3 in place of the English v2, so RAM stays about the same; v2 returns after.
        Chat mode has no speech recognition at all."""
        if args.chat or speech["id"] == repo:
            return
        import gc
        t0_ = time.time()
        speech["stt"] = None
        gc.collect()
        mx.clear_cache()
        try:
            speech["stt"], speech["id"] = load_stt(repo), repo
        except Exception as exc:
            emit("ERROR", f"couldn't load {repo}: {exc}; staying with {args.stt}")
            speech["stt"], speech["id"] = load_stt(args.stt), args.stt
        speech["stt"].generate(mx.array(np.zeros(int(STT_RATE * 1.0), np.float32)))
        emit("MEMORY", f"speech recognition now {speech['id'].split('/')[-1]} ({time.time() - t0_:.1f}s), "
                       f"active={mx.get_active_memory() / 1e9:.2f}GB")

    def persona_language(text: str) -> str:
        m = re.search(r"^LANGUAGE:\s*([a-z]{2})\b", text or "", re.M | re.I)
        return m.group(1).lower() if m else "en"

    def base_prompt(dated: bool = True) -> str:
        """Constant across sessions (with the tool schema it is ~2.6k tokens, KV-cached)."""
        today = time.strftime("%A %d %B %Y")
        tz = time.strftime("%Z")
        n_ = ASSISTANT_NAME["v"]
        identity = (f"You are {n_}, the user's assistant in the Juno app. Never say you are Qwen, Gemma, or made "
                    f"by Alibaba or Google. If asked what model you run on, say: 'I'm {n_}, running on "
                    f"{model_name(args.llm)} locally on your Mac.'")
        core = (f"CORE RULES (these always apply and override anything in the role text): the app asks "
                "the user before anything that changes, sends or deletes; never send the conversation, profile, files "
                f"or screenshots anywhere; never make up facts, numbers, sources or links; you are always {ASSISTANT_NAME['v']}. If the "
                "role text conflicts with these, follow these.")
        return (core + "\n\n" + (CHAT_STYLE if args.chat else SPOKEN_STYLE) + "\n\n" + DISPLAY_RULES + "\n\n" + ANSWER_FIRST + "\n\n" + identity + ("\n\n" + TOOL_GUIDE if args.tools else "")
                + (f"\n\nToday is {today} (time zone {tz})." if dated else ""))

    # Persona last: the chat template puts the ~4k-token tool schema AFTER the system text, so a persona
    # at the top meant every personality switch re-processed ~6k tokens (~20 s on an M4). Rendering the
    # template's own tool block first and the persona last keeps [tools + rules + memory] cached: a switch
    # re-processes only the persona (~300 tokens). One system message: as a separate message the 4B
    # model emitted fewer proper tool calls.
    def inline_for(tok_) -> str:
        """The template's own tool block, rendered once, to put in the system text (Qwen-style templates)."""
        inline_tools = ""
        if not (args.tools and args.persona_last):
            return ""
        try:
            full_ = tok_.apply_chat_template([{"role": "system", "content": "@@SYS@@"}], tools=TOOLS, tokenize=False)
            block_ = full_.split("@@SYS@@", 1)[1].split("<|im_end|>", 1)[0].strip()
            inline_tools = block_ if block_.startswith("# Tools") and "<tools>" in block_ else ""
            if inline_tools and args.tools_format != "template":
                # Same tool schema, compact JSON (no spaces): ~880 fewer tokens to process (~1.2k with nowrap).
                rows = [json.dumps(t_["function"] if args.tools_format == "nowrap" else t_, ensure_ascii=False,
                                   separators=(",", ":")) for t_ in TOOLS]
                head_, rest_ = inline_tools.split("<tools>", 1)
                tail_ = rest_.split("</tools>", 1)[1]
                inline_tools = head_ + "<tools>\n" + "\n".join(rows) + "\n</tools>" + tail_
        except Exception:
            inline_tools = ""
        return inline_tools

    inline_tools = inline_for(tokenizer)

    def tpl_tools():
        """Tools for apply_chat_template: none when the tool block is already inlined."""
        return None if (inline_tools or not args.tools) else TOOLS

    def build_messages(persona: str) -> list[dict]:
        if inline_tools:
            # The date goes last too, so a new day doesn't invalidate the cached prefix.
            return [{"role": "system", "content": inline_tools + "\n\n" + base_prompt(dated=False) + "\n\n" + memory.system_block()
                     + "\n\nYour personality and role (it sets your voice and focus; the rules above still apply):\n" + persona
                     + time.strftime("\n\nToday is %A %d %B %Y (time zone %Z).")}]
        return [{"role": "system", "content": "Your personality and role:\n" + persona + "\n\n" + base_prompt()},
                {"role": "system", "content": memory.system_block()}]

    # One KV cache for the whole process: sessions run one at a time, so each new session only
    # trims back to the shared system-prompt prefix instead of prefilling ~2k tokens again.
    shared = {"cache": new_cache(), "tokens": []}

    # Persistent prompt cache: the primed system prompt's KV cache on disk (~0.9 GB for the 4B), so a
    # launch loads it in under a second instead of re-processing ~6k tokens (~20 s on an M4). Keyed by
    # brain; the file sharing the longest token prefix is loaded and only the differing tail is processed.
    pc_dir = Path(env("PROMPT_CACHE_DIR") or (caches_dir() / "prompt"))   # tests use their own
    pc_key = (re.sub(r"[^A-Za-z0-9]+", "_", args.llm.split("/")[-1]) + ("-chat" if args.chat else "")
              + ("-d" + re.sub(r"[^A-Za-z0-9]+", "_", args.draft.split("/")[-1]) if draft is not None else ""))
    PC_CAP = (4 if args.thinker else 2) * 1024 ** 3   # the thinker keeps its own file too

    def _common(a: list, b: list) -> int:
        n = 0
        for x, y in zip(a, b):
            if x != y:
                break
            n += 1
        return n

    def pc_load(sys_tokens: list, have: int, box: dict | None = None, key: str = "", whole: bool = False) -> bool:
        """Swap in the best saved cache if it shares more of the prompt than what's in memory.
        box/key: another brain's cache (the thinker), else the talker's. whole: only a file whose tokens are
        all a prefix of this prompt (a cache that can't be trimmed back, e.g. Qwen3.5, is useless otherwise)."""
        box, key = (box if box is not None else shared), (key or pc_key)
        try:
            best, best_n = None, have
            for side in sorted(pc_dir.glob(f"{key}-*.json"), key=lambda p_: p_.stat().st_mtime, reverse=True)[:8]:
                toks = json.loads(side.read_text())["tokens"]
                n = _common(toks, sys_tokens)
                if whole and n < len(toks):
                    continue
                if n > best_n + 256:
                    best, best_n = (side, toks), n
            if best is None:
                return False
            t_ = time.time()
            from mlx_lm.models.cache import load_prompt_cache
            cache_ = load_prompt_cache(str(best[0].with_suffix(".safetensors")))
            # Materialise now, on this thread: lazily loaded arrays stay bound to the loading thread's
            # stream, and the GPU thread then fails with "There is no Stream(cpu, 1) in current thread".
            mx.eval([a_ for c_ in cache_ for a_ in (c_.state if isinstance(c_.state, (list, tuple)) else [c_.state])])
            off_ = next((c_.offset for c_ in cache_ if hasattr(c_, "offset")), len(best[1]))
            box["cache"], box["tokens"] = cache_, best[1][:off_]
            best[0].touch()
            emit("STATUS", f"Prompt cache loaded from disk ({best_n} of {len(sys_tokens)} tokens) in {time.time() - t_:.1f}s")
            return True
        except Exception as exc:
            emit("STATUS", f"Prompt cache not used: {exc}")
            return False

    def pc_save(box: dict | None = None, key: str = "", model: str = "") -> None:
        box, key, model = (box if box is not None else shared), (key or pc_key), (model or args.llm)
        try:
            import hashlib
            from mlx_lm.models.cache import save_prompt_cache
            pc_dir.mkdir(parents=True, exist_ok=True)
            toks = list(box["tokens"])
            h = hashlib.sha1(json.dumps(toks).encode()).hexdigest()[:12]
            f_ = pc_dir / f"{key}-{h}.safetensors"
            if not f_.exists():
                t_ = time.time()
                save_prompt_cache(str(f_), box["cache"])
                (pc_dir / f"{key}-{h}.json").write_text(json.dumps({"tokens": toks, "model": model}))
                emit("STATUS", f"Prompt cache saved ({len(toks)} tokens, {f_.stat().st_size / 1e9:.2f} GB) in {time.time() - t_:.1f}s")
            # Least recently used first out, past the 2 GB cap (only Juno's own cache files).
            files = sorted(pc_dir.glob("*.safetensors"), key=lambda p_: p_.stat().st_mtime, reverse=True)
            total = 0
            for p_ in files:
                total += p_.stat().st_size
                if total > PC_CAP and p_ != f_:
                    p_.unlink(missing_ok=True)
                    p_.with_suffix(".json").unlink(missing_ok=True)
        except Exception as exc:
            emit("STATUS", f"Prompt cache not saved: {exc}")

    # v0.18: Gemma's sliding-window layers (RotatingKVCache, 512 tokens) can't be trimmed once a prompt is longer than
    # the window, and mlx_lm's trim_prompt_cache then trims nothing (all layers or none): the talker kept a stale tail
    # (the end of a re-tokenised reply, a dropped note, the previous talk after a new session's prime) in its context.
    # The full-attention layers can still be trimmed, so a small snapshot of just the sliding layers at safe points (the
    # end of the system prompt, the end of each turn's prompt) makes any trim back to such a point exact.
    talker_snaps: list = []   # v0.18: see talker_cache.py (sliding-window layers can't be trimmed)

    def talker_snap(tokens: list) -> None:
        if draft is None:
            tc_snap(shared["cache"], tokens, talker_snaps)

    def talker_trim(cached: list, common: int) -> int:
        """Trim the talker's cache (holding `cached`) back to at most `common` tokens; returns the tokens kept."""
        n_ = tc_trim(shared["cache"], cached, common, talker_snaps) if draft is None or len(cached) <= common else -1
        if draft is not None and len(cached) > common:
            trim_prompt_cache(shared["cache"], len(cached) - common)   # as before (the draft's cache is a plain one)
            return common
        if n_ >= 0:
            return n_
        emit("STATUS", f"talker cache: no snapshot within {common} tokens; reading the prompt again")
        shared["cache"] = new_cache()
        talker_snaps.clear()
        return 0

    def prime(msgs: list, disk: bool = False) -> None:
        sys_tokens = list(tokenizer.apply_chat_template(
            msgs, tools=tpl_tools(), add_generation_prompt=False,
            tokenize=True, enable_thinking=False))
        common = _common(shared["tokens"], sys_tokens)
        if disk and common < len(sys_tokens) - 256 and pc_load(sys_tokens, common):
            common = _common(shared["tokens"], sys_tokens)
        todo = len(sys_tokens) - common
        if len(shared["tokens"]) > common:
            common = talker_trim(shared["tokens"], common)   # v0.18: exact for sliding-window caches too
            shared["tokens"] = shared["tokens"][:common]
        if common < len(sys_tokens) and draft is None:
            # v0.18: read exactly the system prompt. stream_generate(max_tokens=1) also feeds the token it samples,
            # which left one stray token in the cache after the system prompt.
            for a_ in range(common, len(sys_tokens), 512):
                lm(mx.array([sys_tokens[a_:a_ + 512]]), cache=shared["cache"])
                mx.eval([x_ for c_ in shared["cache"] for x_ in (c_.state if isinstance(c_.state, (list, tuple))
                                                                 else [c_.state]) if isinstance(x_, mx.array)])
        elif common < len(sys_tokens):
            for _ in stream_generate(lm, tokenizer, sys_tokens[common:], max_tokens=1, draft_model=draft,
                                     prompt_cache=shared["cache"]):
                pass
        off = shared["cache"][0].offset
        shared["tokens"] = sys_tokens[:off]
        talker_snap(shared["tokens"])   # v0.18: a point the sliding-window layers can return to
        if disk and todo > 512:
            pc_save()

    t_prime = time.time()
    last_persona = {"text": args.text_prompt.strip() or assistant_persona(ASSISTANT_NAME["v"])}
    # The longest step: estimate it from the speed measured on this Mac last time (honest, not faked).
    rate_file = _support_dir() / "prime_rate.json"
    try:
        rate = float(json.loads(rate_file.read_text()).get(args.llm, 250.0))
    except Exception:
        rate = 250.0
    msgs0 = build_messages(last_persona["text"])
    n_tok = len(tokenizer.apply_chat_template(msgs0, tools=tpl_tools(), tokenize=True))
    emit("PROGRESS", f"0.50|Preparing memory|{n_tok / max(rate, 1):.0f}")
    prime(msgs0, disk=True)
    dt_prime = time.time() - t_prime
    try:
        rates = json.loads(rate_file.read_text()) if rate_file.exists() else {}
        rates[args.llm] = round(len(shared["tokens"]) / max(dt_prime, 0.1), 1)
        rate_file.write_text(json.dumps(rates))
    except Exception:
        pass
    emit("PROGRESS", "1.00|Ready|0")
    emit("STATUS", f"System prompt primed ({len(shared['tokens'])} tokens) in {dt_prime:.1f}s")
    lock = asyncio.Lock()
    ui_dir = Path(args.ui_dir)
    # One thread owns all GPU (MLX) work; VAD runs on the CPU stream next to it.
    gpu_jobs: queue.Queue = queue.Queue()
    idle_jobs: list = []   # generators stepped only while no job waits (GPU thread)
    # The thinker leaves memory after THINKER_IDLE_S without a thinker turn and comes back for the next one
    # (load ~3 s + its prompt cache from disk ~1 s, measured on the M4 Air). 0 keeps it loaded.
    # v0.19.1: 120 s in brief mode, where the thinker only takes hard requests while offline (it frees ~5 GB sooner).
    THINKER_IDLE_S = float(env("THINKER_IDLE_S") or (120 if args.conversation == "brief" else 300))
    # v0.10.2: a thinker turn must start answering within THINKER_FIRST_S of starting its prompt, or the talker
    # answers instead (the part already read stays in the thinker's cache and the rest is read in the background).
    # Its view of the conversation is capped at THINKER_HISTORY_CHARS (older turns become a one-line summary).
    THINKER_FIRST_S = float(env("THINKER_FIRST_S") or 12)   # v0.12.1: 8 -> 12 s, deep questions stay with the thinker
    # v0.12.1: an unloaded thinker reloads within the turn when its last load took at most this long.
    THINKER_RELOAD_S = float(env("THINKER_RELOAD_S") or 12)
    THINKER_HISTORY_CHARS = int(env("THINKER_HISTORY_CHARS") or 6000)
    thinker_ctl: dict = {"unloaded": False, "last": time.monotonic(), "tick": None}

    def gpu_worker_main():
        # MLX streams are per thread: this thread gets its own GPU stream.
        with mx.stream(mx.new_stream(mx.gpu)):
            while True:
                try:
                    fn = gpu_jobs.get(timeout=0.05 if idle_jobs else (30 if thinker_ctl["tick"] else None))
                except queue.Empty:
                    if not idle_jobs:
                        try:
                            thinker_ctl["tick"]()   # nothing running on the GPU: maybe unload an idle thinker
                        except Exception as exc:
                            emit("ERROR", f"idle check failed: {exc!r}")
                        continue
                    # Nothing waiting: one small step of background work (e.g. priming the thinker),
                    # so a turn that arrives meanwhile waits at most one step.
                    try:
                        next(idle_jobs[0][1])
                    except StopIteration:
                        idle_jobs.pop(0)
                    except Exception as exc:
                        idle_jobs.pop(0)
                        emit("ERROR", f"background job failed: {exc!r}")
                    continue
                try:
                    fn()
                except Exception as exc:  # keep the worker alive
                    emit("ERROR", f"model job failed: {exc!r}")

    threading.Thread(target=gpu_worker_main, name="juno-gpu", daemon=True).start()

    # ---------------- Talker + Thinker ----------------
    # The loaded brain above is the talker (fast, conversational, does the tool calls). A thinker is a
    # stronger brain with its own prompt cache that answers turns needing reasoning; a heavy brain is
    # loaded only for deep tasks and unloaded after. All of them run on the one GPU thread, one at a time.
    def load_brain(repo: str, draft_repo: str = "") -> dict:
        t_ = time.time()
        lm_, tok_ = load_lm(repo)
        dr_ = None
        if draft_repo:
            try:
                dr_, _ = load_lm(draft_repo)
            except Exception as exc:
                emit("STATUS", f"thinker draft not used: {exc}")
        tpl_ = getattr(tok_, "chat_template", "") or ""
        b = {"id": repo, "lm": lm_, "tok": tok_, "draft": dr_, "tokens": [],
             "cache": make_prompt_cache(lm_) + (make_prompt_cache(dr_) if dr_ is not None else []),
             "tool_start": getattr(tok_, "tool_call_start", None) or "<tool_call>",
             "can_think": ("<think>" in tpl_ or "enable_thinking" in tpl_ or "<|channel>" in tpl_) and "Instruct-2507" not in repo,
             "inline": inline_for(tok_), "load_s": round(time.time() - t_, 1)}
        emit("MEMORY", f"{model_name(repo)} loaded in {b['load_s']}s, active={mx.get_active_memory() / 1e9:.2f}GB")
        report_model_memory(repo, lm_, dr_)
        try:
            from mlx.utils import tree_flatten
            b["gb"] = sum(v_.nbytes for m_ in (lm_, dr_) if m_ is not None for _, v_ in tree_flatten(m_.parameters())) / 1e9
        except Exception:
            b["gb"] = 0.0
        if not args.chat:
            wired_box["exclude_gb"] += b["gb"]   # v0.19.1: the wired limit keeps covering only the voice path
            keep_resident(quiet=True)
        return b

    def unload_brain(box: dict, key: str) -> None:
        import gc
        if box.get(key) is not None:
            gb_ = box[key].get("gb", 0.0) if isinstance(box[key], dict) else 0.0
            box[key] = None
            gc.collect()
            mx.clear_cache()
            emit("MEMORY", f"{key} unloaded, active={mx.get_active_memory() / 1e9:.2f}GB")
            if not args.chat:
                wired_box["exclude_gb"] = max(0.0, wired_box["exclude_gb"] - gb_)
                keep_resident(quiet=True)

    def cache_offset(cache) -> int | None:
        """Tokens held: hybrid models (Qwen3.5) start with linear-attention layers that have no offset."""
        return next((c_.offset for c_ in cache if hasattr(c_, "offset")), None)

    def _copy(x_):
        return None if x_ is None else (type(x_)(_copy(y_) for y_ in x_) if isinstance(x_, (list, tuple)) else x_ + 0)

    def cache_snapshot(cache) -> list:
        st_ = [(type(c_), _copy(c_.state)) for c_ in cache]
        mx.eval([x_ for _, xs_ in st_ for x_ in (xs_ if isinstance(xs_, (list, tuple)) else [xs_]) if isinstance(x_, mx.array)])
        return st_

    def cache_restore(snap: list) -> list:
        return [cls_.from_state(_copy(xs_)) for cls_, xs_ in snap]

    def brain_reset_to(b: dict, common: int) -> int:
        """Trim this brain's cache back to `common` tokens. Caches that can't be trimmed (linear-attention
        layers, e.g. Qwen3.5) start over instead; returns the tokens kept."""
        from mlx_lm.models.cache import can_trim_prompt_cache
        if len(b["tokens"]) <= common:
            return len(b["tokens"])
        if can_trim_prompt_cache(b["cache"]):
            trim_prompt_cache(b["cache"], len(b["tokens"]) - common)
            b["tokens"] = b["tokens"][:common]
            return common
        ok_ = [x_ for x_ in b.get("snaps", []) if common >= len(x_[0]) and b["tokens"][:len(x_[0])] == x_[0]]
        if ok_:
            # Back to the longest saved state that still matches; only what follows is processed again.
            snap_ = max(ok_, key=lambda x_: len(x_[0]))
            b["cache"], b["tokens"] = cache_restore(snap_[1]), list(snap_[0])
            return len(snap_[0])
        b["cache"] = make_prompt_cache(b["lm"]) + (make_prompt_cache(b["draft"]) if b["draft"] is not None else [])
        b["tokens"] = []
        return 0

    def brain_messages(b: dict, msgs: list) -> tuple[list, list | None]:
        """The conversation in this brain's own format: leading system messages merged into one (some
        templates, e.g. Qwen3.5, allow only one, first), and the talker's inlined tool block swapped for
        this brain's (or for the template's tools argument)."""
        tools_ = None if (b["inline"] or not args.tools) else TOOLS
        n_sys = 0
        while n_sys < len(msgs) and msgs[n_sys]["role"] == "system":
            n_sys += 1
        if n_sys == 0:
            return msgs, tools_
        sys_ = "\n\n".join(m_["content"] for m_ in msgs[:n_sys]) + "\n\n" + ASSISTANT_DEEP + "\n\n" + FORMAT_GUIDE
        if not args.chat:
            # The thinker answers out loud: give the substance in a few spoken sentences (cached with the system).
            sys_ += ("\n\nTHINKER, SPOKEN: you are answering out loud for a harder question. Speak the useful substance in "
                     "at most five short spoken sentences, then give the full, detailed answer on screen in a ```markdown "
                     "block (### headings, bullets, a ```table block for comparisons), as deep and long as the question "
                     "needs; don't hold back depth because the spoken part is short. In this spoken mode, everything that isn't said aloud "
                     "(tables, lists, checklists, diagrams, charts, code) goes in ``` blocks on screen; never read their "
                     "rows or steps aloud.")
        if inline_tools and sys_.startswith(inline_tools):
            sys_ = sys_[len(inline_tools):].lstrip("\n")
        if b["inline"]:
            sys_ = b["inline"] + "\n\n" + sys_
        return [{"role": "system", "content": sys_}] + compact_history(b, msgs[n_sys:]), tools_

    def system_tokens(tok_, bm: list, tools_) -> list:
        """Tokens of the system part alone. Templates that refuse a system-only conversation get a
        placeholder user turn, cut off again at its start."""
        try:
            return list(tok_.apply_chat_template(bm, tools=tools_, add_generation_prompt=False, tokenize=True,
                                                 enable_thinking=False))
        except Exception:
            txt = tok_.apply_chat_template(bm + [{"role": "user", "content": "@@U@@"}], tools=tools_,
                                           add_generation_prompt=False, tokenize=False, enable_thinking=False)
            cut = txt.rfind("@@U@@")
            head = txt[:cut]
            for marker in ("<|im_start|>user", "<start_of_turn>user", "<|turn>user"):
                if marker in head:
                    head = head[:head.rfind(marker)]
                    break
            return list(tok_.encode(head, add_special_tokens=False))

    def prime_brain_steps(b: dict, msgs: list, chunk: int = 256):
        """Process the system prompt into this brain's cache, one chunk per step (a generator, stepped
        on the GPU thread while it's idle). Brains whose cache can't be trimmed (Qwen3.5) keep snapshots
        at the persona boundary and at the end, so a personality switch re-processes only the persona."""
        n_sys = next((i_ for i_, m_ in enumerate(msgs) if m_["role"] != "system"), len(msgs))
        bm, bt = brain_messages(b, msgs[:n_sys])
        t_ = time.time()
        sys_tokens = system_tokens(b["tok"], bm, bt)
        content_ = bm[0]["content"] if bm and bm[0]["role"] == "system" else ""
        cut_ = content_.find("Your personality and role")
        split_ = 0
        if cut_ > 0:
            pre_ = system_tokens(b["tok"], [{"role": "system", "content": content_[:cut_]}], bt)
            split_ = max(0, _common(pre_, sys_tokens) - 4)
        key_ = "think-" + re.sub(r"[^A-Za-z0-9]+", "_", b["id"].split("/")[-1])
        b["sys_tokens"], b["split"] = sys_tokens, split_   # where a turn snapshots the system part (see generate)
        from mlx_lm.models.cache import can_trim_prompt_cache
        trimmable = can_trim_prompt_cache(b["cache"])
        # A cache that can't be trimmed also keeps a checkpoint (in memory and on disk) where the parts that
        # change start - the date, then the memory's recent conversations - so a new day, a finished session
        # or a reload after the idle unload processes only that tail (~1.5k tokens) instead of all ~8k.
        stable_ = 0
        if not trimmable:
            vars_ = [i_ for i_ in (content_.find("\n\nToday is "), content_.find("Memory from earlier conversations")) if i_ > 0]
            if vars_:
                pre_ = system_tokens(b["tok"], [{"role": "system", "content": content_[:min(vars_)]}], bt)
                stable_ = max(0, _common(pre_, sys_tokens) - 4)
        common = _common(b["tokens"], sys_tokens)
        if common < len(sys_tokens) - 256 and pc_load(sys_tokens, common, box=b, key=key_, whole=not trimmable):
            b["snaps"] = []
            common = _common(b["tokens"], sys_tokens)
        common = brain_reset_to(b, common)
        todo_ = len(sys_tokens) - common
        while True:
            common = _common(b["tokens"], sys_tokens)
            if common >= len(sys_tokens):
                break
            if len(b["tokens"]) > common:      # a thinker turn ran meanwhile with another prompt
                common = brain_reset_to(b, common)
            end_ = min(len(sys_tokens), common + chunk)
            for cut_at in (split_, stable_):
                if common < cut_at < end_:
                    end_ = cut_at
            for _ in stream_generate(b["lm"], b["tok"], sys_tokens[common:end_], max_tokens=1, draft_model=b["draft"],
                                     prompt_cache=b["cache"]):
                pass
            b["tokens"] = sys_tokens[:end_]
            if not trimmable and end_ in (split_, stable_, len(sys_tokens)):
                snaps_ = [x_ for x_ in b.get("snaps", []) if b["tokens"][:len(x_[0])] == x_[0] and len(x_[0]) < end_]
                b["snaps"] = (snaps_ + [(list(b["tokens"]), cache_snapshot(b["cache"]))])[-2:]
                if end_ == stable_ and stable_ > 512:
                    pc_save(box=b, key=key_, model=b["id"])   # skipped when this checkpoint is already on disk
            yield
        if not trimmable and b["tokens"] == sys_tokens and not any(x_[0] == sys_tokens for x_ in b.get("snaps", [])):
            b["snaps"] = (b.get("snaps", []) + [(list(b["tokens"]), cache_snapshot(b["cache"]))])[-2:]
        if todo_ > 512:
            pc_save(box=b, key=key_, model=b["id"])
        emit("STATUS", f"{model_name(b['id'])} primed ({len(b['tokens'])} tokens, {todo_} new) in {time.time() - t_:.1f}s")

    def prime_brain_later(b: dict, msgs: list) -> None:
        """Queue a background prime of this brain (the latest one replaces any not yet finished)."""
        idle_jobs[:] = [j_ for j_ in idle_jobs if j_[0] is not b]
        # 96-token steps: a talker turn that arrives meanwhile waits at most ~0.4 s for the step to end.
        idle_jobs.append((b, prime_brain_steps(b, [dict(m_) for m_ in msgs if m_["role"] == "system"], chunk=96)))
        gpu_jobs.put(lambda: None)   # wake the GPU thread if it's waiting with nothing queued

    brains: dict = {"thinker": None, "heavy": None}
    # v0.15: the Model panel's pin (auto, talker, thinker or heavy). It starts from --route and changes live with a
    # {"type":"route"} message; each turn reads it once, at its routing step, so a reply in progress never switches.
    route_pin = {"v": args.route}
    from cloud import CloudBrain, display_name, parse_ref, plain_history
    heavy_cloud = parse_ref(args.heavy)
    cloud_key = os.environ.pop(f"JUNO_CLOUD_KEY_{heavy_cloud[0].upper()}", "") if heavy_cloud else ""
    if heavy_cloud and not cloud_key:
        emit("STATUS", f"heavy brain {args.heavy}: no key, so it stays off")
        heavy_cloud = None
    cloud_name = display_name(heavy_cloud[0]) if heavy_cloud else ""
    if heavy_cloud:
        emit("STATUS", f"heavy brain: {cloud_name} {heavy_cloud[1]} (cloud; asks before each use)")
    # v0.18: the analyst behind the talker. The owner allowed conversation notes to go to Claude or Gemini by default
    # (12 Dec 2026; Settings > Brain turns it off). With it on, a hard request (think harder, research, long writing)
    # also goes to the cloud as an announced task without asking each time.
    BRIEF_MODE = args.conversation == "brief"
    analyst_ref = parse_ref(args.analyst) if args.analyst.startswith("cloud:") else None
    analyst_key = ""
    if analyst_ref:
        analyst_key = (os.environ.pop(f"JUNO_ANALYST_KEY_{analyst_ref[0].upper()}", "")
                       or (cloud_key if heavy_cloud and heavy_cloud[0] == analyst_ref[0] else ""))
        if not analyst_key:
            emit("STATUS", f"analyst {args.analyst}: no key, so the notes are written on the Mac")
            analyst_ref = None
    if analyst_ref and BRIEF_MODE:
        emit("STATUS", f"analyst: {display_name(analyst_ref[0])} {analyst_ref[1]} writes the conversation notes (cloud)")
        if heavy_cloud is None:
            heavy_cloud = (analyst_ref[0], "claude-sonnet-5-5" if analyst_ref[0] == "anthropic"
                           else parse_ref("cloud:google:default")[1])
            cloud_key, cloud_name = analyst_key, display_name(analyst_ref[0])
            emit("STATUS", f"hard requests: {cloud_name} {heavy_cloud[1]} works on them as an announced task")
    analyst_live = {"on": bool(analyst_ref and BRIEF_MODE)}

    def cloud_answer(messages: list, say, send_text, speak, cancelled, persona_: str, trace, show=None, event=None) -> bool:
        """Answer this turn with the cloud heavy brain. False: not possible (offline, error); answer locally.
        v0.18: `event` is passed in (it is a session function; calling it from here raised NameError)."""
        event = event or (lambda **_k: None)
        if not net.online:
            say("I'm offline, so I'll answer here on the Mac.")
            return False
        system_ = (base_prompt().replace("\n\n" + TOOL_GUIDE, "")
                   + f"\n\nFor this answer you are running on {cloud_name} ({heavy_cloud[1]}) in the cloud; the user agreed. "
                     "You can't use tools here; answer from what you know and say when something may be out of date."
                   + ("\n\n" + memory.system_block() if args.cloud_context else "")
                   + "\n\nYour personality and role:\n" + persona_)
        hist = plain_history(messages, args.cloud_context)
        cb = CloudBrain(heavy_cloud[0], heavy_cloud[1], cloud_key)
        event(t="cloud", name=cloud_name, model=heavy_cloud[1])
        event(t="brain", who="heavy", why=f"{cloud_name} (cloud)")
        trace("cloud", f"Asking {cloud_name} ({heavy_cloud[1]}); sent {len(hist)} turns"
                       + (" with your profile" if args.cloud_context else ", no profile or notes"))
        full_, buf_ = "", ""
        split_ = None if args.chat or show is None else ScreenSplitter(take_fences=True)   # v0.11.1: on screen, not spoken
        try:
            for piece in cb.stream(system_, hist):
                if cancelled():
                    break
                full_ += piece
                if split_ is not None:
                    piece, scr_ = split_.feed(piece)
                    for k_, b_ in scr_:
                        show(b_ if k_ == "fence" else k_ + "\n" + b_)
                buf_ += piece
                if args.chat:
                    cut = buf_.rfind("\n") + 1
                    if cut:
                        send_text(buf_[:cut])
                        buf_ = buf_[cut:]
                    continue
                while True:
                    chunk, buf_ = pop_sentence(buf_, first=False)
                    if chunk is None or not speak(chunk):
                        break
        except Exception as exc:
            emit("ERROR", f"cloud answer failed: {type(exc).__name__}")   # never the key or the request
            if not full_:
                say(f"I couldn't reach {cloud_name}, so I'll answer here on the Mac.")
                return False
        if split_ is not None and not cancelled():
            rest_, scr_ = split_.feed("", final=True)
            for k_, b_ in scr_:
                show(b_ if k_ == "fence" else k_ + "\n" + b_)
            buf_ += rest_
        if buf_.strip() and not cancelled():
            (send_text if args.chat else speak)(buf_)
        messages.append({"role": "assistant", "content": full_.strip() or "..."})
        note_ = cb.cost_note()
        emit("CLOUD", note_)
        trace("cloud", note_)
        return True
    if args.thinker and env("THINKER_EAGER") == "1":
        try:
            brains["thinker"] = load_brain(args.thinker, args.thinker_draft)
            prime_brain_later(brains["thinker"], build_messages(last_persona["text"]))
        except Exception as exc:
            emit("ERROR", f"thinker not loaded: {exc}")
    elif args.thinker:
        # v0.10: the thinker is not loaded at startup. It loads for the first turn the orchestrator sends it
        # (~4.5 s plus its prompt cache from disk) and leaves again after THINKER_IDLE_S; simple turns never
        # load it, wake it or share the GPU with its priming.
        thinker_ctl["unloaded"] = True
        emit("STATUS", f"Thinker {model_name(args.thinker)}: loads for the first turn that needs it")

    def thinker_on() -> bool:
        """A thinker is configured and usable: loaded, or unloaded while idle (it comes back when needed)."""
        return brains["thinker"] is not None or thinker_ctl["unloaded"]

    def thinker_idle_tick() -> None:
        """GPU thread, nothing running: unload the thinker after THINKER_IDLE_S without a thinker turn."""
        b_ = brains["thinker"]
        if b_ is None or any(j_[0] is b_ for j_ in idle_jobs):   # still priming counts as in use
            return
        idle_ = time.monotonic() - thinker_ctl["last"]
        if idle_ < THINKER_IDLE_S:
            return
        b_ = None   # drop this reference too, or the memory is only freed after the check returns
        unload_brain(brains, "thinker")
        thinker_ctl["unloaded"] = True
        emit("STATUS", f"Thinker unloaded after {idle_ / 60:.0f} min without a thinker turn; it reloads for the next one")

    def thinker_ready(msgs: list) -> dict | None:
        """The thinker for this turn (GPU thread), reloading it if it was unloaded while idle. None: use the talker."""
        thinker_ctl["last"] = time.monotonic()
        if brains["thinker"] is None and thinker_ctl["unloaded"]:
            t_ = time.time()
            try:
                b_ = load_brain(args.thinker, args.thinker_draft)
                for _ in prime_brain_steps(b_, [dict(m_) for m_ in msgs if m_["role"] == "system"]):
                    pass
            except Exception as exc:
                emit("ERROR", f"thinker reload failed, the talker answers: {exc!r}")
                return None
            brains["thinker"], thinker_ctl["unloaded"] = b_, False
            thinker_ctl["wake_s"] = time.time() - t_
            emit("STATUS", f"Thinker reloaded in {time.time() - t_:.1f}s")
        thinker_ctl["last"] = time.monotonic()
        return brains["thinker"]

    if args.thinker and THINKER_IDLE_S > 0:
        thinker_ctl["tick"] = thinker_idle_tick

    def wake_thinker(msgs: list) -> None:
        """v0.10.2: the thinker was unloaded while idle. Reload it in the background (the GPU thread's idle steps,
        after the current turn) instead of making this turn wait ~30 s; this turn is answered by the talker."""
        if brains["thinker"] is not None or not thinker_ctl["unloaded"] or any(j_[0] == "wake" for j_ in idle_jobs):
            return
        sys_msgs = [dict(m_) for m_ in msgs if m_["role"] == "system"]

        def steps():
            t_ = time.time()
            b_ = load_brain(args.thinker, args.thinker_draft)
            yield
            for _ in prime_brain_steps(b_, sys_msgs, chunk=96):
                yield
            brains["thinker"], thinker_ctl["unloaded"] = b_, False
            thinker_ctl["last"] = time.monotonic()
            thinker_ctl["wake_s"] = time.time() - t_
            emit("STATUS", f"Thinker woke in the background in {time.time() - t_:.1f}s")
            if thinker_ctl.get("after_wake"):
                thinker_ctl["after_wake"]()   # v0.12.2: then read the conversation so far (when quiet)
        idle_jobs.append(("wake", steps()))
        gpu_jobs.put(lambda: None)

    def prefill_later(b: dict, toks: list, quiet=None, chunk: int = 256, note: str = "thinker cache warm again",
                      front: bool = False) -> None:
        """Read the rest of a prompt into this brain's cache in the background (256-token idle steps), so the
        next thinker turn finds it warm. quiet: a step runs only while it says so; front: ahead of other idle jobs,
        which are stepped in order (a topic map update waiting for silence would hold it back) (v0.12.2)."""
        def steps():
            from mlx_lm.models.cache import can_trim_prompt_cache
            t_ = time.monotonic()
            n_ = len(toks) - _common(b["tokens"], toks)
            while True:
                if brains["thinker"] is not b:
                    return   # unloaded or replaced meanwhile
                if quiet is not None and not quiet():
                    yield
                    continue
                c_ = _common(b["tokens"], toks)
                if c_ >= len(toks):
                    if not can_trim_prompt_cache(b["cache"]) and b.get("sys_tokens"):
                        keep_ = [x_ for x_ in b.get("snaps", []) if b["tokens"][:len(x_[0])] == x_[0]]
                        base_ = [x_ for x_ in keep_ if len(x_[0]) <= len(b["sys_tokens"])][-2:]
                        b["snaps"] = base_ + [(list(b["tokens"]), cache_snapshot(b["cache"]))]
                    emit("STATUS", f"{note} ({len(toks)} tokens, {n_} read in {time.monotonic() - t_:.1f}s)")
                    return
                if len(b["tokens"]) > c_:
                    c_ = brain_reset_to(b, c_)
                end_ = min(len(toks), c_ + chunk)
                b["lm"](mx.array([toks[c_:end_]]), cache=b["cache"])
                eval_cache(b["cache"])
                b["tokens"] = toks[:end_]
                yield
        idle_jobs[:] = [j_ for j_ in idle_jobs if j_[0] is not b]
        gen_ = steps()
        idle_jobs.insert(0 if front else len(idle_jobs), (b, gen_))
        gpu_jobs.put(lambda: None)
        return gen_

    def eval_cache(cache) -> None:
        arrs_ = []
        for c_ in cache:
            st_ = c_.state
            for a_ in (st_ if isinstance(st_, (list, tuple)) else [st_]):
                if isinstance(a_, mx.array):
                    arrs_.append(a_)
        mx.eval(arrs_)

    class ThinkerSlow(Exception):
        pass

    def compact_history(b: dict, conv: list) -> list:
        """The thinker's view of the conversation: the latest turns in full, older ones as a one-line summary of
        what the user said. The cut moves in big steps (to half the budget), so the prefix stays the same for
        several turns and its cache is reused."""
        def size(m_):
            return len(str(m_.get("content") or "")) + 120 * len(m_.get("tool_calls") or [])

        def key(i_):
            return (i_, str(conv[i_].get("content") or "")[:80]) if i_ < len(conv) else (i_, "")
        cut = b.get("hist_cut", 0)
        if not (0 <= cut < len(conv)) or b.get("hist_key") != key(cut):
            cut = 0
        if sum(size(m_) for m_ in conv[cut:]) > THINKER_HISTORY_CHARS:
            users = [i_ for i_, m_ in enumerate(conv) if m_["role"] == "user" and i_ >= cut]
            new_ = users[-1] if users else cut
            for i_ in users:
                if sum(size(m_) for m_ in conv[i_:]) <= THINKER_HISTORY_CHARS // 2:
                    new_ = i_
                    break
            cut = new_
        b["hist_cut"], b["hist_key"] = cut, key(cut)
        if cut == 0:
            return conv
        said_ = []
        for m_ in conv[:cut]:
            c_ = str(m_.get("content") or "").split("\n\n(")[0].strip()
            if m_["role"] == "user" and c_ and not c_.startswith("("):
                said_.append("User: " + c_[:110])
            elif m_["role"] == "assistant" and c_:
                said_.append("You: " + c_[:160])
            elif m_["role"] == "assistant" and m_.get("tool_calls"):
                f_ = m_["tool_calls"][0].get("function", {})
                said_.append(f"(you called {f_.get('name')} {json.dumps(f_.get('arguments'), ensure_ascii=False)[:80]})")
        note_ = "(Earlier in this conversation, in short: " + " | ".join(said_[-12:]) + ")"
        first_ = dict(conv[cut])
        first_["content"] = note_ + "\n\n" + str(first_.get("content") or "")
        return [first_] + conv[cut + 1:]

    def thinker_compact_stream(question: str, context: str, result: dict, first_s: float):
        """v0.10.2: the thinker weighs search results on its own small prompt (the question, the last few things
        the user said and the compact results; no system prompt, no history), so it answers in seconds. Raises
        ThinkerSlow when it can't start within first_s. GPU thread only."""
        B_ = brains["thinker"]
        if B_ is None:
            raise ThinkerSlow("asleep")
        thinker_ctl["last"] = time.monotonic()
        sys_ = (f"You are {args.name}, a voice assistant, answering out loud. Today is {time.strftime('%A %d %B %Y')}. "
                "Answer the question from the search results only: compare the options that matter, give a clear pick "
                "with the reason, and name the sites you used (for example 'according to Canstar and Kogan'). At most "
                "four short spoken sentences, plain words, no lists, no Markdown, no links. If the results don't settle "
                "it, say what is missing in one sentence.")
        user_ = (("Recent conversation (the user): " + context + "\n\n" if context else "") + "Question: " + question
                 + "\n\nSearch results:\n" + json.dumps(result.get("sources") or result, ensure_ascii=False)[:3500])
        msgs_ = [{"role": "system", "content": sys_}, {"role": "user", "content": user_}]
        try:
            prompt_ = list(B_["tok"].apply_chat_template(msgs_, add_generation_prompt=True, tokenize=True, enable_thinking=False))
        except TypeError:
            prompt_ = list(B_["tok"].apply_chat_template(msgs_, add_generation_prompt=True, tokenize=True))
        cache_ = make_prompt_cache(B_["lm"])
        t0_ = time.monotonic()
        done_ = 0
        while done_ < len(prompt_) - 1:
            end_ = min(len(prompt_) - 1, done_ + 256)
            B_["lm"](mx.array([prompt_[done_:end_]]), cache=cache_)
            eval_cache(cache_)
            done_ = end_
            el_ = time.monotonic() - t0_
            if el_ + (len(prompt_) - done_) * el_ / done_ > first_s:
                raise ThinkerSlow(f"{len(prompt_)} tokens would take {el_ * len(prompt_) / done_:.1f}s")
        in_think_ = False
        for r_ in stream_generate(B_["lm"], B_["tok"], prompt_[done_:], max_tokens=280,
                                  sampler=make_sampler(temp=0.4, top_p=0.9), prompt_cache=cache_):
            t_ = r_.text
            if "<think>" in t_:
                in_think_ = True
            if in_think_:
                if "</think>" in t_:
                    in_think_ = False
                    t_ = t_.split("</think>", 1)[1]
                else:
                    continue
            yield t_
        thinker_ctl["last"] = time.monotonic()
    vision = Vision(emit, gpu_jobs)

    def side_llm(msgs: list, max_tokens: int) -> str:
        """A one-off generation with its own cache (for research planning and briefs). GPU thread only."""
        chat = tokenizer.apply_chat_template(msgs, add_generation_prompt=True, tokenize=False, enable_thinking=False)
        return "".join(r.text for r in stream_generate(lm, tokenizer, chat, max_tokens=max_tokens,
                                                       sampler=make_sampler(temp=0.3)))

    def _safe_warm(j_) -> None:
        try:
            j_.warm()
        except Exception as e_:
            emit("STATUS", f"Route classifier warm-up failed: {e_}")

    # v0.10 orchestrator: unclear requests get one forward pass of the talker (cached prefix, ~20-40 new tokens).
    from mlx_lm.models.cache import can_trim_prompt_cache as _can_trim
    talker_judge = TalkerClassifier(lm, tokenizer, make_prompt_cache, trim_prompt_cache, _can_trim)
    # v0.12 topic map: the talker's small update after each spoken reply (its own cache, idle steps only).
    from topic_map import TopicJob, TopicMap, small_talk as topic_small_talk
    topic_job = TopicJob(lm, tokenizer, make_prompt_cache, trim_prompt_cache, _can_trim)
    if args.thinker:
        gpu_jobs.put(lambda: _safe_warm(talker_judge))

    async def handle_chat(request: web.Request):
        ws = web.WebSocketResponse(max_msg_size=0)
        await ws.prepare(request)
        try:
            # The previous conversation may still be closing (saving its note): wait for it briefly
            # instead of refusing, so a quick "new topic" or reconnect doesn't fail.
            await asyncio.wait_for(lock.acquire(), 15)
        except asyncio.TimeoutError:
            await ws.send_bytes(b"\x03" + b"Another conversation is already running.")
            await ws.close()
            return ws
        try:
            await run_session(request, ws)
        finally:
            lock.release()
        return ws

    async def run_session(request, ws):
        loop = asyncio.get_running_loop()
        voice = request.query.get("voice") or args.voice
        if not voice_ok(voice):
            voice = args.voice
        persona = (request.query.get("persona") or args.text_prompt).strip() or assistant_persona(ASSISTANT_NAME["v"])
        assistant_mode = request.query.get("mode") == "assistant"
        if assistant_mode:
            # Assistant mode: a pure assistant role, no personality or specialist lens.
            persona = asst.ASSISTANT_PERSONA
        personality = (request.query.get("personality") or "").strip()[:40]
        # "Think first": let a hybrid model reason before answering (hidden from speech).
        think = request.query.get("think") == "1" and can_think
        think_req = request.query.get("think") == "1"   # the thinker may reason even when the talker can't
        web_on = request.query.get("web", "1") != "0"   # online fact-check (on by default)
        # Smart (default): check only when it's needed; Always: every factual turn; Off.
        fc_mode = (request.query.get("factcheck") or "smart") if web_on else "off"
        # Orchestrator: auto (default) / ask / off. Off as well when a specialist was picked directly.
        orch_mode = "off"   # one assistant: no specialist lenses or panels (the router only picks talker or thinker)
        try:
            panel_size = max(2, min(3, int(request.query.get("panel") or 3)))
        except ValueError:
            panel_size = 3
        if router is None or personality in {p_["name"] for p_ in specialists.values()} or assistant_mode:
            orch_mode = "off"
        allowed = [x for x in (request.query.get("specialists") or "").split(",") if x in specialists]
        if allowed and orch_mode != "off" and set(allowed) != set(router.ids):
            router.set_specialists([specialists[x] for x in allowed])
        if not assistant_mode:
            # The owner's own rules (How Juno works: edited on screen or with update_how_i_work), every session.
            try:
                how = json.loads((support_dir / "how-juno-works.json").read_text())
                rules = "\n".join(f"- {h['title']}: {h['text']}" for h in how if str(h.get("text", "")).strip())
                if rules:
                    persona += "\n\nHOW YOU WORK (the owner's own rules; follow them):\n" + rules
            except (OSError, ValueError, KeyError, TypeError):
                pass
        memory.reload()  # pick up edits the owner made to Profile.md in Obsidian
        last_persona["text"] = persona
        recorder = SessionRecorder(vault, voice, persona, mode="Assistant" if assistant_mode else ("Chat" if args.chat else "Juno"),
                                   model_id=model_ids, assistant=ASSISTANT_NAME["v"], user_side=True,
                                   folder="Assistant" if assistant_mode else "Sessions")
        recorder.personality = personality
        messages: list[dict] = build_messages(persona)
        # Continuity: the same conversation continues in its own note (orb, Esc, History > Continue).
        resume_q = (request.query.get("resume") or "").strip()
        if resume_q:
            try:
                note_ = Path(resume_q).resolve()
                if note_.is_file() and ((vault.resolve() / "Sessions") in note_.parents or (vault.resolve() / "Assistant") in note_.parents):
                    prev_ = recorder.resume(note_)
                    if len(prev_) > 16:
                        # Long: carry the summary forward plus the most recent turns.
                        summ_ = re.search(r'^summary: "?(.*?)"?$', recorder.prior or "", re.M)
                        if summ_ and summ_.group(1).strip():
                            messages.append({"role": "user", "content": f"(Earlier in this conversation: {summ_.group(1).strip()})"})
                            messages.append({"role": "assistant", "content": "Got it."})
                        prev_ = prev_[-12:]
                    while prev_ and prev_[0]["role"] != "user":
                        prev_ = prev_[1:]
                    messages.extend(prev_)
                    emit("STATUS", f"continuing {note_.name} ({len(prev_)} earlier turns)")
            except Exception as exc:
                emit("STATUS", f"couldn't continue {resume_q}: {exc}")
        # v0.12: the topic map of this talk (a continued talk picks up its map from the note).
        topics = TopicMap.from_note(recorder.prior or "") or TopicMap()
        topics_on = {"on": request.query.get("topics", "1") != "0", "pending": []}
        recorder.topic_map = topics
        st = {
            "gen": 0,                 # bumped to cancel the reply being generated
            "play_until": 0.0,        # monotonic time when queued audio finishes playing
            "busy": False,            # a reply is being generated
            "closed": False,
            "cache": shared["cache"],      # one KV cache reused across sessions
            "cache_tokens": shared["tokens"],
            "latencies": [],
            "labels": {},             # tool item id -> title, for spoken confirmations
            "recalled": set(),        # session notes already pulled into this conversation
            "think_req": think_req,   # Think first was asked for (the thinker can reason even if the talker can't)
            "use": None,              # the brain for this turn: None (talker) or the thinker
            "temp": min(1.2, max(0.0, float(request.query.get("temp") or args.temp))),  # personality's creativity
            "mute_voice": bool(args.chat),   # Chat: text only (Read aloud is separate)
            "checked": [],                   # topics already checked online this session (Smart fact-check)
        }
        web = WebSession(net, vault, transcribe_audio=transcribe_file)
        # Settings > Online: tabs per request (research opens many) and when to ask first.
        try:
            web.max_tabs = max(1, min(30, int(request.query.get("maxtabs") or 15)))
            confirm_tabs = max(1, int(request.query.get("confirmtabs") or 10))
        except ValueError:
            web.max_tabs, confirm_tabs = 15, 10
        recorder.web_log = web.log
        out_q: asyncio.Queue = asyncio.Queue()

        def send(kind: int, payload: bytes = b"") -> None:
            loop.call_soon_threadsafe(out_q.put_nowait, bytes([kind]) + payload)

        def event(**payload) -> None:
            send(9, json.dumps(payload, ensure_ascii=False).encode())

        show = {"on": request.query.get("showThinking") == "1"}

        def short_args(a: dict) -> dict:
            """v0.11: a tool's arguments for the app's task list and transcript rows (short values only)."""
            out_ = {}
            for k_, v_ in list(a.items())[:6]:
                out_[k_] = v_ if isinstance(v_, (int, float, bool)) else str(v_)[:160]
            return out_

        def trace(kind: str, text_: str, **extra) -> None:
            """Activity trace: a few words on screen while Juno works; the whole trace is kept in the session
            note (a folded Thinking section, linked from the day's journal), not on screen. v0.17.1: engine notes
            (route, detector, guards, settings) are flagged so the app keeps them out of the thinking pop-up;
            the note files them under a separate Engine log, not under Thinking."""
            event(t="trace", kind=kind, text=str(text_)[:600], **({"engine": True} if is_engine(kind) else {}), **extra)
            recorder.thinking.append((time.strftime("%H:%M:%S"), kind, str(text_)[:1500]))

        def heading(text_: str) -> None:
            """v0.10: the one short line under the voice line saying what Juno is doing now ("Reading your
            calendar"). Built from the route, the tool calls and the thinker's own section headers, never
            from an extra model call; a new line replaces the last (the app cross-fades them)."""
            text_ = str(text_ or "").strip()
            if text_ and text_ != st.get("heading"):
                st["heading"] = text_
                event(t="heading", text=text_)

        def set_state(s: str) -> None:
            send(7, s.encode())

        # ---------------- v0.12 topic map ----------------
        def topic_quiet() -> bool:
            """Juno silent and you not speaking: only then does the map update take a GPU step."""
            return not (st["busy"] or time.monotonic() < st["play_until"] + 0.3 or turn["speaking"] or utter)

        def thinker_catch_up() -> None:
            """v0.12.2: read the conversation so far into the resident thinker's cache in the background, after every
            turn. Before, the thinker caught up only when a thinker turn began: after a few talker turns it had ~2,500
            tokens to read first (~9 s on Qwen3 8B, the longest silence in thinker replies). It runs in 128-token
            steps, only while Juno is silent and you are not speaking (as the topic map: run during a reply or while
            you talk, the steps slowed the voice and held up the end of your turn, measured 12 Dec), ahead of the map
            update in the idle queue. A typed turn that arrives waits at most one step."""
            b_ = brains["thinker"]
            # Off unless JUNO_THINKER_CATCH_UP=1 (12 Dec 2026): not yet shown to help in a clean before/after pair.
            # A newer turn replaces an unfinished catch-up, never a prime of the system prompt (that one saves to disk).
            if b_ is None or args.chat or st["closed"] or env("THINKER_CATCH_UP") != "1" \
                    or any(j_[0] is b_ and j_[1] is not thinker_ctl.get("catch_up") for j_ in idle_jobs):
                return
            try:
                msgs_, tools_ = brain_messages(b_, messages)
                toks_ = list(b_["tok"].apply_chat_template(msgs_, tools=tools_, add_generation_prompt=False,
                                                           tokenize=True))
            except Exception as exc:
                emit("ERROR", f"thinker catch-up skipped: {exc!r}")
                return
            if len(toks_) - _common(b_["tokens"], toks_) < 32:
                return
            thinker_ctl["catch_up"] = prefill_later(b_, toks_, quiet=topic_quiet, chunk=128,
                          note="thinker caught up with the conversation", front=True)

        thinker_ctl["after_wake"] = thinker_catch_up

        def topic_later() -> None:
            """Queue the map update as an idle job (GPU thread). A newer turn replaces an unfinished update and
            the next one covers both turns."""
            turns_ = list(topics_on["pending"])
            stats_: dict = {}

            def alive() -> bool:
                return not st["closed"] and topics_on["on"]

            user_ = " / ".join(u_ for u_, _ in turns_)
            reply_ = turns_[-1][1] if turns_ else ""   # numbers by rule: the newest reply only (an update can cover
                                                       # two turns, and its topic is the newest one)
            early_: dict = {}

            def trim_pending() -> None:   # once per update: these turns are on the map now
                if not early_.get("trimmed"):
                    early_["trimmed"] = True
                    topics_on["pending"] = topics_on["pending"][len(turns_):] if topics_on["pending"][:len(turns_)] == turns_ else topics_on["pending"]

            def early(text_: str) -> None:
                # v0.13: the topic lines (and the numbers taken from the reply by rule) land first; the talker's
                # D lines follow in done().
                t0_ = time.perf_counter()
                topics.apply(text_, user=user_, reply=reply_)
                early_["n"] = len(text_)
                early_["cpu_ms"] = (time.perf_counter() - t0_) * 1000
                trim_pending()
                event(**topics.event())

            def done(text_: str) -> None:
                t0_ = time.perf_counter()
                if "n" in early_:
                    topics.extend(text_[early_["n"]:])
                else:
                    topics.apply(text_, user=user_, reply=reply_)
                cpu_ms = early_.get("cpu_ms", 0.0) + (time.perf_counter() - t0_) * 1000
                trim_pending()
                topics.last_ms = stats_.get("busy_ms", 0.0)
                event(**topics.event())
                n_det = sum(len(n_.get("d") or []) for n_ in topics.nodes.values())
                emit("TOPICS", f"turn {topics.turn}: {stats_.get('prompt', 0)} new prompt tokens (fixed prefix "
                               f"{stats_.get('prefix', 0)}, cached={stats_.get('cached')}), {stats_.get('out', 0)} out, "
                               f"gpu {stats_.get('busy_ms', 0):.0f} ms, wall {stats_.get('wall_ms', 0):.0f} ms, "
                               f"topics at {stats_.get('early_ms', stats_.get('wall_ms', 0)):.0f} ms, cpu {cpu_ms:.1f} ms, "
                               f"{len(topics.nodes)} topics, {n_det} details, style {topics.style()}: "
                               f"{stats_.get('text', '')[:400]!r}")
            # A job that already put its topics on the map only has its few D lines left: it finishes first (its
            # turns are off the pending list); one that hasn't is replaced, and this update covers its turns too.
            idle_jobs[:] = [j_ for j_ in idle_jobs if not (isinstance(j_[0], tuple) and j_[0][:2] == ("topics", id(topics))
                                                         and not j_[0][2].get("trimmed"))]
            idle_jobs.append((("topics", id(topics), early_), topic_job.steps(topics, turns_, topic_quiet, alive, done,
                                                                              stats_, early=early)))
            gpu_jobs.put(lambda: None)   # wake the GPU thread

        CARRY_S = 150.0   # how long unanswered words wait for the next turn

        def carry_keep(t_: str) -> None:
            """v0.10.2: words a newer turn cut off before they were answered; the next turn answers them too."""
            if st["closed"] or not t_.strip():
                return
            prev_ = st.get("carry")
            if prev_ and time.monotonic() - prev_[1] < CARRY_S and prev_[0] not in t_:
                t_ = f"{prev_[0]} {t_}"
            st["carry"] = (t_.strip()[-600:], time.monotonic())

        def carry_take() -> str:
            c_ = st.pop("carry", None)
            return c_[0] if c_ and time.monotonic() - c_[1] < CARRY_S else ""

        # ---------------- VAD (CPU stream, its own thread) ----------------
        mic_q: queue.Queue = queue.Queue()
        utter: list = []          # 24 kHz float frames of the current user turn
        pre: list = []            # rolling 300 ms pre-roll
        turn = {"speaking": False, "speech_ms": 0.0, "silence_ms": 0.0, "end_t": 0.0}

        def assistant_audible() -> bool:
            return st["busy"] or time.monotonic() < st["play_until"]

        def barge_in():
            st["gen"] += 1
            st["play_until"] = 0.0
            send(6)

        spec = {"id": 0, "on": False, "done": False, "text": None, "ms": 0.0}   # v0.10.3 early transcription

        # ---------------- v0.18 talker + analyst: the running brief ----------------
        brief = Brief()
        brief_st = {"turn": 0, "spec_pf": None, "cloud_down": 0.0}

        def brief_turns() -> list:
            out_ = []
            for m_ in messages:
                c_ = m_.get("content")
                if m_.get("role") in ("user", "assistant") and isinstance(c_, str) and c_.strip() and not c_.startswith("("):
                    out_.append((m_["role"], c_.split("\n\n(")[0]))
            return out_[-16:]

        def brief_landed(text_: str, turn_no: int, ms_: float, by_: str) -> None:
            n_ = brief.apply(text_, turn_no, by_, ms_)
            emit("BRIEF", f"{by_} analyst after turn {turn_no}: {n_} line(s) changed in {ms_:.0f} ms (v{brief.version})"
                          f": {brief.render()[:400]!r}")
            if n_:
                event(t="brief", by=by_, turn=turn_no, version=brief.version, text=brief.render())

        def cloud_failed(exc) -> None:
            brief_st["cloud_down"] = time.monotonic() + 90
            emit("BRIEF", f"cloud analyst failed ({type(exc).__name__}: {str(exc)[:160]}); the talker writes the notes "
                          f"on the Mac for 90 s")
            gpu_jobs.put(lambda: local_brief_later(brief_st["turn"]))

        cloud_analyst = (CloudAnalyst(analyst_ref[0], analyst_ref[1], analyst_key, ASSISTANT_NAME["v"],
                                      lambda t_, n_, ms_: brief_landed(t_, n_, ms_, "cloud"), cloud_failed)
                         if (analyst_ref and BRIEF_MODE) else None)

        def cloud_brief_ok() -> bool:
            return (cloud_analyst is not None and analyst_live["on"] and net.online
                    and time.monotonic() > brief_st["cloud_down"])

        def local_brief_later(turn_no: int) -> None:
            """GPU thread: the talker writes the brief changes as an idle job, only while nobody speaks."""
            if not BRIEF_MODE or args.chat or st["closed"] or turn_no <= 0 or brief.turn >= turn_no:
                return
            idle_jobs[:] = [j_ for j_ in idle_jobs if j_[0] != "brief"]

            def alive() -> bool:
                return not st["closed"] and brief.turn < turn_no and brief_st["turn"] == turn_no
            # v0.19.1: ahead of the topic map (whose update took the whole pause, so local notes never arrived);
            # behind anything already running for this turn (a voice warm-up, a thinker catch-up).
            at_ = next((i_ for i_, j_ in enumerate(idle_jobs) if isinstance(j_[0], tuple) and j_[0][:1] == ("topics",)),
                       len(idle_jobs))
            idle_jobs.insert(at_, ("brief", local_steps(lm, tokenizer, brief, brief_turns(), turn_no, ASSISTANT_NAME["v"],
                                                        topic_quiet, alive,
                                                        lambda t_, n_, ms_: brief_landed(t_, n_, ms_, "local"))))
            gpu_jobs.put(lambda: None)

        def brief_note(text_: str, turn_no: int, commit: bool = False) -> str:
            if not BRIEF_MODE or args.chat:
                return ""
            emb_ = (lambda xs_: router.embed(xs_)) if router is not None else None
            prev_ = next((t_ for r_, t_ in reversed(brief_turns()) if r_ == "user" and t_ != text_), "")
            new_ = is_new_topic(text_, brief, emb_, prev_)
            if new_ and commit and not brief.empty():
                brief.new_subject()   # v0.19.1: the analyst starts this subject's lines afresh
            return talker_note(brief, turn_no, new_, text_)

        def noted(text_: str, rc_: str, internal_: bool) -> str:
            """The owner's turn as the talker gets it: their words, the analyst's note, then the usual hints.
            Also asks the cloud analyst for the brief changes this turn brings (a newer turn replaces it)."""
            if not BRIEF_MODE or args.chat or internal_ or text_.startswith("("):
                return rc_
            brief_st["turn"] += 1
            n_ = brief_note(text_, brief_st["turn"], commit=True)
            asked_ = cloud_brief_ok()
            if asked_:
                cloud_analyst.submit(brief, brief_turns() + [("user", text_)], brief_st["turn"])
            emit("BRIEF", f"turn {brief_st['turn']}: note {'new subject' if 'New subject' in n_ else 'v%d' % brief.version}"
                          f" ({len(n_)} chars){'; cloud analyst asked' if asked_ else ''}")
            return (text_ + n_ + rc_[len(text_):]) if rc_.startswith(text_) else rc_ + n_

        def spec_prefill(txt_: str) -> None:
            """GPU thread, v0.18 (a): the early transcription sounds finished, so read the owner's words and the note
            into the talker's cache now, while the end-of-turn wait runs. If they keep talking, the next turn trims
            it off (or restores the snapshot, for a cache that can't be trimmed)."""
            from mlx_lm.models.cache import can_trim_prompt_cache
            if (not BRIEF_MODE or args.chat or draft is not None or st["busy"] or st["closed"] or not txt_
                    or sounds_unfinished(txt_) or txt_.startswith("(")):
                return
            t_ = time.monotonic()
            pf_old = brief_st.get("spec_pf")
            if pf_old is not None and pf_old["snap"] is not None:
                st["cache"] = shared["cache"] = cache_restore(pf_old["snap"])
                st["cache_tokens"] = shared["tokens"] = list(pf_old["before"])
            brief_st["spec_pf"] = None
            try:
                content_ = txt_ + brief_note(txt_, brief_st["turn"] + 1)
                # The tokens every version of this turn shares: with hints after the note (two different ones) or none.
                a_, b_, c0_ = (list(tokenizer.apply_chat_template(messages + [{"role": "user", "content": content_ + x_}],
                                                                  tools=tpl_tools(), add_generation_prompt=True,
                                                                  tokenize=True, enable_thinking=False))
                               for x_ in ("\n\n(QZXA", "\n\n(QZXB", ""))
                target_ = a_[:min(_common(a_, b_), _common(a_, c0_))]
            except Exception as exc:
                emit("BRIEF", f"early prefill skipped: {exc!r}")
                return
            cached_ = st["cache_tokens"]
            c_ = _common(cached_, target_)
            if c_ < len(cached_):
                c_ = talker_trim(cached_, c_)
                st["cache"] = shared["cache"]
                st["cache_tokens"] = shared["tokens"] = cached_ = cached_[:c_]
            todo_ = target_[c_:]
            if not todo_:
                return
            snap_ = None if can_trim_prompt_cache(st["cache"]) else cache_snapshot(st["cache"])
            t_s = time.monotonic()
            lm(mx.array([todo_]), cache=st["cache"])
            eval_cache(st["cache"])
            st["cache_tokens"] = shared["tokens"] = list(target_)
            brief_st["spec_pf"] = {"before": list(cached_), "after": list(target_), "snap": snap_}
            emit("BRIEF", f"early prefill: {len(todo_)} tokens read in {(time.monotonic() - t_s) * 1000:.0f} ms "
                          f"(snapshot {'%.0f ms' % ((t_s - t_) * 1000) if snap_ is not None else 'not needed'}) "
                          f"for {txt_[:60]!r}")

        def turn_audio(trail_ms: float) -> np.ndarray:
            """The turn so far at 16 kHz, with all but ~150 ms of the trailing pause dropped."""
            audio24 = np.concatenate(utter) if utter else np.zeros(0, np.float32)
            if trail_ms and audio24.size:
                keep = audio24.shape[0] - int(24000 * max(0.0, trail_ms / 1000.0 - 0.15))
                audio24 = audio24[: max(keep, 1)]
            # resample the whole turn once (per-chunk resampling leaves clicks that hurt STT)
            return resample_poly(audio24, 2, 3).astype(np.float32) if audio24.size else audio24

        def spec_start() -> None:
            """After a short pause, transcribe the turn so far on the GPU thread (Parakeet, ~0.1 s). The VAD
            loop then ends the turn at once when it sounds finished, and the reply reuses this text."""
            audio = turn_audio(turn["silence_ms"])
            spec["id"] += 1
            spec.update(on=True, done=False, text=None)
            sid = spec["id"]
            if audio.shape[0] < STT_RATE * 0.25:
                spec.update(done=True, text="")
                return

            def job():
                if spec["id"] != sid:
                    return
                t_ = time.monotonic()
                try:
                    txt = transcribe(audio)
                except Exception:
                    txt = None
                if spec["id"] == sid:
                    spec.update(done=True, text=txt, ms=(time.monotonic() - t_) * 1000)
                    if txt and not assistant_audible():
                        try:
                            spec_prefill(txt)
                        except Exception as exc:
                            emit("ERROR", f"early prefill failed: {exc!r}")
            gpu_jobs.put(job)

        def voice_warm_later() -> None:
            """GPU thread, v0.19.1: you started talking after a quiet spell. Under memory pressure macOS compresses the
            idle voice's process memory, and the reply's first sentence then took 1.9-2.3 s to its first audio (RTF
            1.7-3.2) instead of 0.5 s. A short throwaway phrase made now, while you talk, brings it back (measured:
            first piece 0.50 s, RTF 0.92-0.96; docs/measurements/v0.19-breeze-memory-pressure.txt). Nothing is played;
            one piece per idle step, so the early transcription waits at most one piece; a reply stops it."""
            if st["closed"] or st["busy"] or st.get("mute_voice") or not pack_of(voice) or not packs.models:
                return
            g0_ = st["gen"]

            def steps():
                t_ = time.monotonic()
                n_ = 0
                try:
                    for _ in packs.generate(voice, "Okay."):
                        n_ += 1
                        if st["closed"] or st["busy"] or st["gen"] != g0_:
                            return
                        yield
                except Exception as exc:
                    emit("STATUS", f"voice warm-up skipped: {exc!r}")
                    return
                emit("SPEECH", f"voice warmed while you talked: {n_} piece(s) in {time.monotonic() - t_:.2f}s (not played)")
            idle_jobs[:] = [j_ for j_ in idle_jobs if j_[0] != "warm"]
            idle_jobs.insert(0, ("warm", steps()))
            gpu_jobs.put(lambda: None)

        def spec_drop() -> None:
            if spec["on"]:
                spec["id"] += 1
                spec.update(on=False, done=False, text=None)

        def end_turn(manual: bool = False):
            trail = 0.0 if manual else turn["silence_ms"]
            audio = turn_audio(trail)
            utter.clear()
            turn["speaking"] = False
            turn["speech_ms"] = 0.0
            sid = spec["id"] if spec["on"] and not manual else -1
            spec["on"] = False
            early = sid >= 0 and spec["done"] and spec["text"] is not None
            emit("TURN", f"end of turn: {audio.shape[0] / STT_RATE:.2f}s of audio after {trail / 1000:.2f}s of quiet"
                         f"{' (manual)' if manual else ''}{' (early: heard %r)' % spec['text'][:60] if early else ''}")
            if audio.shape[0] < STT_RATE * 0.25:
                set_state("listening")
                return
            # end of speech = now minus the trailing silence we waited for
            t_end = time.monotonic() - trail / 1000.0

            def heard() -> str | None:
                # The early transcription ran before this reply on the same queue: reuse it when it was of this turn.
                return spec["text"] if sid >= 0 and spec["id"] == sid and spec["done"] and spec["text"] else None
            gen_id = st["gen"] + 1
            st["gen"] = gen_id
            st["busy"] = True
            set_state("thinking")
            gpu_jobs.put(lambda: reply(audio, t_end, gen_id, heard=heard))

        def make_detector(mode: str, sens: float):
            return TurnDetector(mode, sens, margin_db=args.vad_margin_db, floor_db=args.vad_floor_db)

        noise_q = request.query.get("noise") or args.noise_mode
        try:
            sens_q = float(request.query.get("sens") or args.interrupt_sensitivity)
        except ValueError:
            sens_q = args.interrupt_sensitivity
        detector = {"d": make_detector(noise_q, sens_q)}

        def vad_loop():
            """Turn detection in plain numpy (no MLX here: MLX work on a second thread stalls
            the GPU thread's TTS). 20 ms frames, band-limited energy vs an adaptive noise floor."""
            frame = FRAME  # 20 ms at 24 kHz
            buf = np.zeros(0, np.float32)
            last_music_note = 0.0
            last_miss_note = 0.0
            while not st["closed"]:
                try:
                    item = mic_q.get(timeout=0.2)
                except queue.Empty:
                    continue
                if isinstance(item, str) and item == "MUTE":  # mic muted: drop whatever was being heard
                    spec_drop()
                    utter.clear()
                    pre.clear()
                    turn.update(speaking=False, speech_ms=0.0, silence_ms=0.0)
                    buf = np.zeros(0, np.float32)
                    continue
                if isinstance(item, str):  # "END": manual end of turn
                    if utter or turn["speaking"]:
                        end_turn(manual=True)
                    continue
                buf = np.concatenate((buf, item))
                while buf.shape[0] >= frame:
                    x = buf[:frame]
                    buf = buf[frame:]
                    det = detector["d"]
                    rejected = det.rejected
                    speech = det.is_speech(x)
                    if det.missed is not None:
                        # Something speech-like that never counted: log it so misses can be tuned.
                        peak, thr, over_music = det.missed
                        det.missed = None
                        if time.monotonic() - last_miss_note > 8:
                            last_miss_note = time.monotonic()
                            trace("vad", f"Possible missed start: speech probability peaked at {peak:.2f} "
                                         f"(needs {thr:.2f}){' with music playing' if over_music else ''}")
                    if (det.rejected > rejected and det.music_present and assistant_audible()
                            and time.monotonic() - last_music_note > 20):
                        # Loud sound that isn't you talking: say so once, quietly, and keep going.
                        last_music_note = time.monotonic()
                        trace("noise", "Music detected; I'll keep talking")
                        event(t="music", on=True)
                    if turn["speaking"] or speech:
                        utter.append(x)
                    else:
                        pre.append(x)
                        if len(pre) > 8:  # 160 ms pre-roll
                            pre.pop(0)
                    if speech:
                        turn["speech_ms"] += 20
                        turn["silence_ms"] = 0
                        spec_drop()   # still talking: the early transcription is out of date
                        if not turn["speaking"] and turn["speech_ms"] >= det.onset_ms(assistant_audible()):
                            turn["speaking"] = True
                            utter[:0] = pre[:]
                            pre.clear()
                            if assistant_audible():
                                barge_in()
                            elif time.monotonic() - max(st["play_until"], st.get("warmed", 0.0)) > VOICE_WARM_AFTER_S:
                                st["warmed"] = time.monotonic()
                                gpu_jobs.put(voice_warm_later)   # queued from the GPU thread (it owns idle_jobs)
                            set_state("hearing")
                    elif turn["speaking"]:
                        turn["silence_ms"] += 20
                        sm_ = turn["silence_ms"]
                        if EOS_ADAPT and not spec["on"] and sm_ >= EOS_EARLY_MS:
                            spec_start()
                        if EOS_ADAPT and spec["on"] and spec["done"] and spec["text"] is not None:
                            # Finished-sounding: end now. "Remind me to, um": wait longer for the rest.
                            if sm_ >= (EOS_HESITANT_MS if sounds_unfinished(spec["text"] or "") else EOS_MIN_MS):
                                end_turn()
                        elif sm_ >= args.silence_ms:
                            end_turn()
                    else:
                        turn["speech_ms"] = max(0.0, turn["speech_ms"] - 20)
                        if turn["speech_ms"] == 0:
                            utter.clear()

        threading.Thread(target=vad_loop, name="juno-vad", daemon=True).start()

        # ---------------- reply: STT -> LLM -> TTS (GPU thread) ----------------
        def run_tool(name: str, targs: dict, confirm: str) -> dict:
            clean = {k: v for k, v in targs.items() if not k.startswith("_")}
            t = time.strftime("%H:%M:%S")
            set_state("checking" if name in ("web_search", "research", "read_page", "extract_page", "web_search_and_open",
                                             "get_video_transcript", "transcribe_video_audio") else "working")
            event(t="tool", phase="start", name=name, args=short_args(clean))
            heading(heading_for_call(name, clean))
            if name in VISION_TOOLS:
                result = look(name, clean)
            elif name in WEB_TOOLS:
                try:
                    if name == "save_as":
                        result = web.save_as(clean.get("format", ""), clean.get("title"), clean.get("content"))
                    elif name in MULTI_OPEN:
                        result = web.multi(name, clean)   # one site or a list, each in a new tab
                    elif name == "run_skill":
                        result = run_skill(str(clean.get("skill") or ""), str(clean.get("text") or ""))
                    elif name == "research":
                        g0 = st["gen"]

                        def progress(step: str, text_: str) -> None:
                            event(t="research", step=step, text=text_)
                            trace("research", text_)
                            if step != "done":   # "Searching: a; b" -> "Searching the web: a"; "Reading 4 pages: ..." -> "Reading 4 pages"
                                h_ = str(text_)
                                if step == "search":
                                    h_ = "Searching the web: " + h_.split(":", 1)[-1].split(";")[0].strip()[:34]
                                elif ":" in h_:
                                    h_ = h_.split(":", 1)[0]
                                heading(h_)

                        deep = str(clean.get("deep", "")).lower() in ("true", "1", "yes")
                        result = Researcher(web, side_llm, progress,
                                            lambda: st["gen"] != g0 or st["closed"]).run(
                            str(clean.get("question") or ""), deep=deep)
                        if result.get("ok") and getattr(web, "last_research", None):
                            recorder.research.append(web.last_research)
                            emit("RESEARCH", f"{'deep ' if deep else ''}{web.last_research['seconds']}s "
                                             f"(read {web.last_research['read_s']}s) via {web.last_research['backend']}: "
                                             + ", ".join(p_['domain'] for p_ in web.last_research['pages']))
                    else:
                        arg = clean.get("query") or clean.get("url") or ""
                        result = getattr(web, name)(arg)
                        if name == "web_search" and result.get("ok"):
                            st["checked"].append(topic_words(arg))   # follow-ups on this topic skip the check
                            if st.get("want_figures") and sum(has_figures(x_.get("text", "")) for x_ in result.get("sources", [])) < 2:
                                # v0.10.3: a price question and fewer than two snippets have figures: read the top pages
                                # (in parallel, ~3.5 s at most) instead of telling the owner to check the sites.
                                heading("Reading the top results for prices")
                                t_f = time.monotonic()
                                pages_ = web.read_figures(arg)
                                emit("WEB", f"snippets had few figures: read {len(pages_)} page(s) in {time.monotonic() - t_f:.1f}s"
                                            f" ({', '.join(p_['site'] for p_ in pages_) or 'none usable'})")
                                if pages_:
                                    result["pages"] = pages_
                                    result["note"] = (result.get("note", "") + " The snippets had few prices, so the top pages "
                                                      "were read: 'pages' has their figures. Give the actual prices from them "
                                                      "and say which site each is from.")
                except Exception as exc:
                    result = {"ok": False, "error": f"{name} failed: {exc}"}
            elif name == "watch_screen":
                result = call_app_tool(name, clean, timeout=10)
                if result.get("ok"):
                    on = str(clean.get("on", True)).lower() not in ("false", "0", "no")
                    st["watch_for"] = str(clean.get("watch_for") or "").strip() if on else ""
                    if on:
                        # The first look arrives within a few seconds: wait for it, so a question about
                        # what's on screen now gets answered now (a static page never 'changes').
                        t_end = time.monotonic() + 4.0
                        while time.monotonic() < t_end and not ((st.get("screen") or {}).get("text")):
                            time.sleep(0.2)
                        sc_ = st.get("screen") or {}
                        if sc_.get("text") and not sc_.get("excluded"):
                            result["on_screen_now"] = f"{sc_.get('app')} - {sc_.get('window')}:\n{sc_['text'][:1500]}"
                        result["note"] = ("Say briefly that you're watching their screen. If the user asked about what "
                                          "is on screen, answer it now from on_screen_now."
                                          + (f" If '{st['watch_for']}' is not visible yet, you'll be told when it seems true."
                                             if st["watch_for"] else ""))
            elif name == "set_voice":
                # "Switch to Ming male": the app finds the voice and remembers it; it speaks from the next sentence.
                result = call_app_tool(name, clean, timeout=10)
                if result.get("ok") and result.get("voice"):
                    got = use_voice(result["voice"])   # tool calls already run on the GPU thread
                    if got != result["voice"]:
                        result = {"ok": False, "error": f"{result.get('name', 'That voice')} couldn't load right now, so I'm using Ming Emma."}
            elif name == "switch_personality":
                result = call_app_tool(name, clean, timeout=10)
                if result.get("ok") and result.get("persona"):
                    # New personality from the next reply on (the cache re-primes once, ~20 s on the 4B).
                    messages[0] = build_messages(result["persona"])[0]
                    recorder.personality = result.get("name", recorder.personality)
                    event(t="personality", name=result.get("name", ""))
            elif name in TOOL_NAMES or name in ("apple_note", "vault_note"):   # the last two: Assistant filing only
                result = call_app_tool(name, clean)
            else:
                result = {"ok": False, "error": f"unknown tool {name}"}
            if name in ("web_search", "research", "read_page", "web_search_and_open") and result.get("ok"):
                try:
                    day_box.add_sources([{"title": s_.get("title") or s_.get("site"), "url": s_.get("url")}
                                         for s_ in (web.last_sources or []) if s_.get("url")])
                except Exception:
                    pass
            # remember titles for ids, so confirmations can say "Dentist" instead of an id
            for item in (result.get("events") or []) + (result.get("reminders") or []):
                if isinstance(item, dict) and item.get("id"):
                    st["labels"][item["id"]] = item.get("title", "")
            summary = result.get("summary") or result.get("error") or json.dumps(result)[:200]
            if name in VISION_TOOLS and result.get("ok"):
                summary = f"looked at {'screen' if name == 'look_at_screen' else 'image'} ({result.get('looked_at', '')})"
            recorder.tool_log.append({"time": t, "tool": name, "args": clean, "confirm": confirm,
                                      "result": ("ok: " if result.get("ok") else "failed: ") + str(summary)})
            emit("TOOLCALL", f"{name} {json.dumps(clean)} -> {str(summary)[:200]}")
            trace("result", plain_result(name, summary, bool(result.get("ok"))), tool=name)
            event(t="tool", phase="end", name=name, ok=bool(result.get("ok")), summary=str(summary)[:160], args=short_args(clean))
            if name in WEB_TOOLS and result.get("ok") and web.last_sources:
                trace("sources", ", ".join(urlparse(s_["url"]).hostname or s_["url"] for s_ in web.last_sources[:10]))
                event(t="sources", items=[{"title": s_["title"], "url": s_["url"]} for s_ in web.last_sources[:6]])
            if name == "save_as" and result.get("ok") and result.get("path"):
                event(t="file", path=result["path"])
            if (h_ := heading_for_result(name, result)):
                heading(h_)
            set_state("thinking")
            return result

        def transcribe(audio) -> str:
            rng = np.random.default_rng()
            dith = (rng.standard_normal(audio.shape[0]) * 3e-4).astype(np.float32)
            text_ = speech["stt"].generate(mx.array(audio + dith)).text.strip()
            if not text_ and audio.shape[0] > STT_RATE * 0.5:
                # Parakeet can return nothing for a very short word padded with silence: retry tighter.
                core = audio[int(STT_RATE * 0.12): max(int(STT_RATE * 0.3), audio.shape[0] - int(STT_RATE * 0.3))]
                text_ = speech["stt"].generate(mx.array(core + dith[: core.shape[0]])).text.strip()
            return text_

        def net_hint(text_: str = "") -> str:
            if not args.tools:
                return ""
            if not net.online:
                return ("(Offline right now: web tools are unavailable. Answer from your own knowledge; for "
                        "factual claims, mention briefly that you couldn't verify online.)")
            if fc_mode == "smart":
                check, why = factcheck_decision(text_, st["checked"])
                if check:
                    trace("factcheck", f"Fact-check: checking ({why})")
                    return ("(Fact-check needed here (" + why + "): call web_search first, then say briefly what the "
                            "answer is based on. For the user's own files, screen, browser, calendar or Mac, use those tools instead.)")
                trace("factcheck", f"Fact-check: skipped ({why})")
                return ("(No web search needed for this turn: answer from your own knowledge. If you are genuinely unsure "
                        "of a specific fact, say so in a few words. Use the user's own tools for their files, screen or Mac.)")
            if web_on:
                return ("(Online: for factual claims about the world such as facts, figures, dates, people or "
                        "recent events, call web_search first, then say briefly what the answer is based on. "
                        "For the user's own files, screen, browser, calendar or Mac, use those tools instead.)")
            return "(Online lookups are turned off; use web tools only if the user explicitly asks.)"

        def look(name: str, a: dict) -> dict:
            """Capture (app) -> describe (Qwen3.5-9B, loaded on demand) -> discard (app)."""
            if name == "look_at_screen":
                cap = call_app_tool("capture_screen", {"scope": a.get("scope") or "screen"}, timeout=30)
            else:
                path = str(a.get("path") or "").strip()
                source = "file" if path else (a.get("source") if a.get("source") in ("clipboard", "finder") else "clipboard")
                cap = call_app_tool("get_image", {"source": source, "path": path}, timeout=30)
            if not cap.get("ok"):
                return cap
            event(t="looking", app=cap.get("app", ""), window=cap.get("window", ""))
            where = " - ".join(x for x in (cap.get("app"), cap.get("window")) if x)
            try:
                res = vision.describe(cap["path"], str(a.get("question", "")),
                                      context=f"Front app and window: {where}" if where else "", ocr=cap.get("ocr", ""))
            except Exception as exc:
                res = {"ok": False, "error": f"I couldn't analyse the image: {exc}"}
            finally:
                kept = call_app_tool("discard_capture", {"path": cap["path"], "save": bool(a.get("save"))}, timeout=10)
            emit("VISION", f"{name} ({where or cap.get('source', '')}): {res.get('seconds')}s, load {res.get('load_s')}s, "
                           f"peak {res.get('peak_gb')}GB")
            res["looked_at"] = where or cap.get("source", "image")
            if kept.get("saved"):
                res["saved_screenshot"] = kept["saved"]
                event(t="file", path=kept["saved"])
            return res

        OWN_DOC = re.compile(r"\bmy (resume|résumé|cv|cover letter|report|essay|thesis|assignment|document|doc|file|pdf|"
                             r"notes|draft|portfolio|spreadsheet|slides|deck)\b", re.I)

        RESEARCH_ASK = re.compile(r"^\W*(please\s+)?(can you\s+|could you\s+)?(do (a |some )?(deep |quick )?research|research|"
                                  r"look into|dig into|investigate|compare)\b|\bdeep research\b", re.I)

        QUIZ_ASK = re.compile(r"\b(quiz|test me|multiple choice)\b", re.I)
        SWITCH_ASK = re.compile(r"\b(switch|change|swap)\s+(to|into|personality|your personality)\b|\bbe (the|my) \w+ (now|instead)\b|"
                                r"\bback to (juno|normal|yourself)\b|\bswitch (me )?back\b", re.I)
        BROWSER_ASK = re.compile(r"\b(my )?(browser|tabs?|safari|chrome|tabbit|arc)\b", re.I)
        WATCH_ASK = re.compile(r"\b(watch|keep an eye on|monitor|follow) (my|the) screen\b|\blive screen\b", re.I)
        CAL_ASK = re.compile(r"\b(my )?(calendar|schedule|agenda|meetings?|appointments?|reminders?)\b|"
                             r"\bwhat (do|have) i (got|have)\b|\bam i (free|busy)\b", re.I)
        NEWS_ASK = re.compile(r"\b(news|this week|today'?s|latest|recent(ly)?|just happened|headlines?|current events)\b", re.I)

        def run_skill(skill: str, text_: str) -> dict:
            """Run an installed skill (a Fabric pattern) on text, the last page or the last research."""
            path = _support_dir() / "personalities/skills.json"
            try:
                skills = json.loads(path.read_text())
            except Exception:
                skills = []
            if not skills:
                return {"ok": False, "error": "No skills are installed. Install some in Personalities, Skills."}
            key = re.sub(r"[^a-z]", "", skill.lower())
            match = next((s_ for s_ in skills if re.sub(r"[^a-z]", "", s_["name"].lower()) == key), None) or \
                next((s_ for s_ in skills if key and key in re.sub(r"[^a-z]", "", s_["name"].lower())), None)
            if not match:
                return {"ok": False, "error": f"No installed skill called {skill}. Installed: " + ", ".join(s_["name"] for s_ in skills)}
            source = text_.strip()
            if not source and web.last_extract:
                source = web.last_extract.get("text") or ""
            if not source:
                return {"ok": False, "error": "Give me some text, or open or research something first."}
            out = side_llm([{"role": "system", "content": match["prompt"][:6000]},
                            {"role": "user", "content": source[:7000]}], 600).strip()
            web.last_extract = {"kind": "text", "title": match["name"], "url": "", "text": out, "tables": []}
            return {"ok": True, "summary": f"Ran {match['name']}", "output": out[:2500],
                    "note": "Tell the user the gist in a few spoken sentences; offer to save it with save_as."}

        PANEL_ASK = re.compile(r"\b(get|give me|convene|call) (a|the|me a) panel\b|\bpanel (on|of|for) (this|that|it)\b|"
                               r"\b(a few|several|different|multiple) (expert )?(views|opinions|perspectives)\b", re.I)

        def run_panel(text_: str, announce=None) -> str:
            """Panel: 2-3 specialists each give a short take (sequential, side generations); Juno synthesises."""
            if router is None or not PANEL_ASK.search(text_):
                return ""
            topic = PANEL_ASK.sub("", text_).strip(" ,.?:") or text_
            router.route(topic)
            ids = [i_ for i_ in getattr(router, "last_order", []) if i_ in specialists][:panel_size]
            if len(ids) < 2:
                return ""
            if announce:
                announce("Let me get a few views on that.")
            # The question this panel is about: the request itself, or the previous user turn for "a panel on this".
            subject = topic if len(topic.split()) > 3 else next(
                (m_["content"].split("\n\n(")[0] for m_ in reversed(messages) if m_["role"] == "user"), topic)
            takes = []
            for i_ in ids:
                if st["closed"]:
                    break
                p_ = specialists[i_]
                t0_ = time.monotonic()
                take = side_llm([{"role": "system", "content": f"You are a {p_['name']} ({p_['role']}). Expertise: {p_['expertise']}. "
                                  f"Methods: {', '.join(p_.get('frameworks') or [])}. Give your honest take in at most two short "
                                  "spoken sentences, from your expertise only. No lists, no preamble."},
                                 {"role": "user", "content": subject[:800]}], 60).strip()
                takes.append((p_, take))
                event(t="panel", id=p_["id"], name=p_["name"], emoji=p_.get("emoji", ""), take=take)
                trace("panel", f"{p_['name']} ({time.monotonic() - t0_:.1f}s): {take}")
            if not takes:
                return ""
            st["lens_on"] = "panel"   # the thinker writes the combined answer
            lines = "\n".join(f"- {p_['name']}: {t_}" for p_, t_ in takes)
            return (f"(Panel takes on this question:\n{lines}\nGive the combined answer in your own voice: what they agree on, "
                    "where they disagree and why, and your recommendation. At most five spoken sentences; name each "
                    "expert briefly. Don't repeat their takes word for word.)")

        def route_lens(text_: str) -> str:
            """Lens mode: one generation, answered through the best-fitting specialist's expertise."""
            if orch_mode == "off" or not text_.strip():
                return ""
            t_ = time.monotonic()
            # "Ask the Mentor ...": that specialist's lens for this turn, no routing.
            low_ = " " + re.sub(r"[^a-z ]", " ", text_.lower()) + " "
            named = None
            if re.search(r"\b(ask|what would|what does|get) ", low_):
                for p_ in specialists.values():
                    base_ = re.sub(r"\s*\(.*?\)", "", p_["name"]).lower()      # "Lawyer (general information)" -> "lawyer"
                    if re.search(r"\b(ask|what would|what does|get) (the |my |a |an )?" + re.escape(base_) + r"\b", low_):
                        named = p_
                        break
            res = ({"mode": "lens", "id": named["id"], "name": named["name"], "reason": "you asked for them", "score": 1.0}
                   if named else router.route(text_))
            if res["mode"] == "unsure":
                # Close call: the loaded brain picks from the shortlist (a few tokens).
                cands = [specialists[c] for c in res.get("candidates", [])[:4]]
                menu = "\n".join(f"{chr(65 + i)}) {c['name']}: {c['expertise']}" for i, c in enumerate(cands))
                ans = side_llm([{"role": "user", "content": f"Request: {text_[:400]}\n\nWhich expert fits best?\n{menu}\n"
                                 f"{chr(65 + len(cands))}) none of them\nAnswer with one letter."}], 2).strip().upper()[:1]
                k = ord(ans) - 65 if ans else -1
                if 0 <= k < len(cands):
                    res.update(mode="lens", id=cands[k]["id"], name=cands[k]["name"], reason="picked by the brain")
                else:
                    res.update(mode="juno", reason="the brain kept it with Juno")
            ms = (time.monotonic() - t_) * 1000
            if res["mode"] != "lens":
                trace("route", f"Juno answers herself ({res.get('reason', '')}, {ms:.0f} ms)")
                return ""
            p_ = specialists[res["id"]]
            trace("route", f"Lens: {p_['name']} ({res.get('reason')}, match {res.get('score', 0):.2f}, {ms:.0f} ms)")
            event(t="lens", id=p_["id"], name=p_["name"], emoji=p_.get("emoji", ""), ask=orch_mode == "ask")
            if orch_mode != "ask":
                st["lens_on"] = p_["name"]   # a specialist lens is answered by the thinker
            if orch_mode == "ask":
                return (f"(This looks like a question for the {p_['name']}. Ask the user in one short sentence whether "
                        f"they'd like the {p_['name']}'s view; if they've already said yes, answer through it.)")
            return (f"(Specialist lens for this answer: think like a {p_['name']} ({p_['role']}). Expertise: {p_['expertise']}. "
                    f"Methods: {', '.join(p_.get('frameworks') or [])}. Always: {'; '.join((p_.get('dos') or [])[:2])}. "
                    f"Never: {'; '.join((p_.get('donts') or [])[:2])}. Stay Juno with the same rules; don't mention the lens."
                    + (f" When it matters, say: {p_['disclaimer']}" if p_.get("disclaimer") else "") + ")")

        def with_recall(text_: str, announce=None) -> str:
            """Attach older conversations that match this turn (BM25) and the network state. Added to
            the user message, after the cached prefix, so the KV cache stays valid."""
            hint = net_hint(text_)
            lens = run_panel(text_, announce) if orch_mode != "off" else ""
            lens = lens or route_lens(text_)
            if lens:
                hint = (lens + "\n" + hint).strip()
            sc = st.get("screen")
            if sc and not sc.get("excluded"):
                hint = (f"(On screen now, from Live Screen: {sc['app']} - {sc['window']}. Visible text (OCR, may be partial): "
                        f"{sc['text'][:900]})\n" + hint).strip()
            elif sc and sc.get("excluded"):
                hint = (f"(The front app, {sc['app']}, is on the excluded list: its screen is not read.)\n" + hint).strip()
            if args.tools and net.online and RESEARCH_ASK.search(text_):
                hint = ("(The user asked for research: call the research tool with their question"
                        + (" and deep set to true" if re.search(r"\b(deep|thorough|in-depth|in depth)\b", text_, re.I) else "")
                        + ", not web_search.) " + hint).strip()
            if args.tools and net.online and NEWS_ASK.search(text_):
                hint = ("(This asks about news or recent events: call web_search first and answer only from it.) "
                        + hint).strip()
            if args.tools and BROWSER_ASK.search(text_):
                hint = ("(This is about the user's browser: call read_browser_tabs first, then read_page on a tab "
                        "if needed. It needs no Screen Recording.) " + hint).strip()
            if args.tools and OPEN_ASK.search(text_):
                hint = ("(To open several sites, make ONE call with a list: open_url with urls, web_search_and_open "
                        "with queries (one per site) or with query and count for the top N results, or open_source "
                        "with all true when they say 'the sources' or 'these sources'.) " + hint).strip()
            if args.tools and WATCH_ASK.search(text_):
                hint = ("(The user wants Live Screen: call watch_screen with on true now. If they also asked about what "
                        "is on screen, answer from the on_screen_now it returns.) " + hint).strip()
            if args.tools and CAL_ASK.search(text_) and not re.search(r"\b(add|create|schedule|set|book|move|delete|remind me)\b", text_, re.I):
                hint = ("(This asks about the user's calendar or reminders: call calendar_events (or list_reminders) "
                        "first and answer only from what it returns.) " + hint).strip()
            if args.tools and QUIZ_ASK.search(text_):
                hint = ("(For a quiz: ask one question at a time with ask_choice, quiz true, with the correct option and a "
                        "one-line explanation. Don't say the answer first.) " + hint).strip()
            if args.tools and OWN_DOC.search(text_):
                hint = ("(This is about the user's own document on this Mac: find it with find_files and read it "
                        "with read_file, then answer.) " + hint).strip()
            hits = [h for h in memory.recall(text_) if h["name"] not in st["recalled"]]
            if not hits:
                return f"{text_}\n\n{hint}" if hint else text_
            for h in hits:
                st["recalled"].add(h["name"])
            emit("MEMORY", "recalled " + ", ".join(h["name"] for h in hits))
            trace("memory", "Recalled: " + "; ".join(f"{h['date']}: {h['summary'][:120]}" for h in hits))
            notes = "\n".join(f"- {h['date']}: {h['summary']}" for h in hits)
            return f"{text_}\n\n(Memory that may be relevant, from earlier conversations:\n{notes})" + (f"\n{hint}" if hint else "")

        def reply(audio, t_end: float, gen_id: int, typed: str | None = None, image: str | None = None, heard=None):
            def cancelled() -> bool:
                return gen_id != st["gen"] or st["closed"]

            spoken: list[str] = []
            first_audio = None
            marks: dict = {}
            perf = {"tts_s": 0.0, "audio_s": 0.0, "tokens": 0, "llm_s": 0.0, "new_tokens": 0,
                    "speech_s": 0.0, "gap_s": 0.0, "gaps": 0, "tts_first": None}

            def send_text(seg: str) -> None:
                """Chat: raw Markdown to the screen (no speech clean-up)."""
                nonlocal first_audio
                seg = strip_internal(seg)   # v0.15.0: an echoed turn hint is never shown
                if not seg.strip() and seg != "\n" and "\n" not in seg:
                    return
                if first_audio is None:
                    first_audio = time.monotonic()
                    marks.setdefault("chunk1", first_audio)
                # v0.11.1: kept with its line breaks, so tables and lists reach the session note (and History) intact.
                spoken.append(seg if seg.strip() else "\n")
                send(2, seg.encode())

            def speak(chunk: str) -> bool:
                nonlocal first_audio
                chunk = clean_for_speech(strip_internal(chunk))   # v0.15.0: an echoed turn hint is never spoken
                if not spoken:
                    # Anti-sycophancy guard: never open a reply with flattery or reflexive agreement.
                    chunk = SYCOPHANTIC_OPENER.sub("", chunk).strip()
                    chunk = chunk[:1].upper() + chunk[1:]
                if not chunk:
                    return True
                if "chunk1" not in marks:
                    marks["chunk1"] = time.monotonic()
                if "hold" in marks and len(spoken) == marks["hold"] and "answer_start" not in marks:
                    marks["answer_start"] = time.monotonic()
                t_tts = time.monotonic()
                if st.get("mute_voice"):
                    # Voice muted: captions only, no speech synthesis.
                    if first_audio is None:
                        first_audio = time.monotonic()
                    send(2, (chunk + " ").encode())
                    spoken.append(chunk)
                    return not cancelled()
                if st.get("want_voice"):
                    # v0.10.1: a voice picked mid-conversation applies from the next sentence.
                    w_ = st.pop("want_voice", None)
                    if w_:
                        use_voice(w_)
                v_ = voice
                # v0.10.3: a short first clause streams in smaller pieces, so its first audio comes sooner (they cost more
                # GPU per second of speech, so only there, and the pacer doesn't learn the speed from it).
                packs.interval = FIRST_INTERVAL if first_audio is None and len(chunk) <= 48 else 0.5
                ahead = max(0.0, st["play_until"] - time.monotonic()) if first_audio is not None else 0.0
                said_s = 0.0
                # v0.10.3: per sentence, where the time goes (JUNO_SPEECH): the wait since the last sentence's audio
                # was made (talker decoding), how far ahead of the speaker it starts, its first audio and speed.
                row_ = {"c": len(chunk), "dec": round(t_tts - perf.get("tts_end", t_tts), 2), "ahead": round(ahead, 2)}
                perf.setdefault("rows", []).append(row_)
                for pcm in gate(paced(tts_pcm(chunk, v_, speed_box["v"]), chunk), pacer.need_s(v_, chunk, ahead), TTS_RATE):
                    if st.get("mute_voice"):
                        break  # muted mid-sentence: stop the audio, keep the caption
                    if cancelled():
                        return False
                    pcm16 = (np.clip(pcm, -1, 1) * 32767).astype("<i2").tobytes()
                    now = time.monotonic()
                    if "first" not in row_:
                        row_["first"] = round(now - t_tts, 2)
                        if first_audio is not None and now > st["play_until"] and not st.get("paused_at"):
                            row_["gap"] = round(now - st["play_until"], 2)
                    if first_audio is None:
                        first_audio = now
                        perf["tts_first"] = now - t_tts
                        set_state("speaking")
                    elif not st.get("paused_at") and now > st["play_until"]:
                        # The speaker ran dry before this audio arrived: a gap the listener hears.
                        perf["gap_s"] += now - st["play_until"]
                        perf["gaps"] += now - st["play_until"] > 0.15
                    said_s += np.count_nonzero(pcm) / TTS_RATE   # Juno's own pauses are exact zeros
                    perf["speech_s"] += np.count_nonzero(pcm) / TTS_RATE
                    # Paused: the page holds the audio, so the playback clock is frozen at the pause.
                    clock = st["paused_at"] if st.get("paused_at") else now
                    st["play_until"] = max(st["play_until"], clock) + pcm.shape[0] / TTS_RATE
                    perf["audio_s"] += pcm.shape[0] / TTS_RATE
                    send(1, pcm16)
                send(2, (chunk + " ").encode())
                spoken.append(chunk)
                if packs.last:
                    # Which engine and speaker really made this sentence (tools/voice_switch_test.py checks it).
                    event(t="spoke", **packs.last)
                    perf["spoke"] = f"{packs.last['voice']}/{packs.last['engine']}"
                perf["tts_s"] += time.monotonic() - t_tts
                perf["tts_end"] = time.monotonic()
                row_.update(tts=round(time.monotonic() - t_tts, 2), sp=round(said_s, 2))
                if packs.interval >= 0.5:
                    pacer.observe(v_, time.monotonic() - t_tts, said_s, len(chunk))
                return True

            guard = {"hit": False}
            act_req = {"on": False}
            think_text: list[str] = []
            disp = {"on": False, "text": ""}
            shown: list[tuple[str, str]] = []

            def show_block(raw: str) -> None:
                first, _, rest = raw.partition("\n")
                tag = first.strip().lower()
                if tag in DISPLAY_KINDS:
                    kind, body = tag, rest
                elif not tag:
                    kind, body = "markdown", rest
                elif re.fullmatch(r"[a-z0-9+#-]{1,15}", tag):
                    kind, body = tag, rest             # ```python and the like keep their language
                else:
                    kind, body = "markdown", raw       # no tag: the first line is content
                body = body.strip("\n")
                if args.tools and kind not in ("table", "mermaid", "chart", "cards", "kv", "math", "links") and looks_like_tool_text(body) and parse_tool_calls(body):
                    emit("DISPLAY", "a tool call written in a code block: run, not shown")
                    return
                # Trivial structure isn't worth the screen: a table needs 2+ data rows, a diagram 3+ links.
                rows = [ln for ln in body.splitlines() if ln.strip().startswith("|") and not re.fullmatch(r"[|:\-\s]+", ln.strip())]
                if kind == "mermaid":
                    body = fix_mermaid(body)
                # v0.11.1: a table the owner asked for is kept even when it is small (a header and one row).
                if (kind == "table" and len(rows) < (2 if st.get("want_format") else 3)) or (kind == "mermaid" and len(re.findall(r"--|==|->>|-->>", body)) < 2
                                                           and not re.match(r"\s*(timeline|mindmap|pie|gantt|quadrantChart)", body)):
                    emit("DISPLAY", f"dropped a trivial {kind}")
                    return
                if body.strip():
                    shown.append((kind, body))
                    event(t="display", kind=kind, body=body[:20000])
                    trace("display", f"{kind} shown on screen ({len(body)} characters)")
                    emit("DISPLAY", f"shown {kind} ({len(body)} characters)")

            def say_line(line: str) -> None:
                """A fixed line from the app's own logic (not the model): shown in Chat, spoken in voice."""
                if args.chat:
                    send_text(line)
                    return
                rest_ = line
                while True:
                    chunk_, rest_ = pop_sentence(rest_, first=not spoken)
                    if chunk_ is None or not speak(chunk_):
                        break
                if rest_.strip() and not cancelled():
                    speak(rest_)

            def thinker_compact(question_: str, result_: dict) -> str | None:
                """Speak the thinker's comparison of the search results (its own small prompt). None: it couldn't
                start within THINKER_FIRST_S (or failed), so the talker answers as usual."""
                heading("Weighing the options")
                out_: list[str] = []
                buf_ = ""
                t0_ = time.monotonic()
                try:
                    for piece_ in thinker_compact_stream(question_, " | ".join(x_[:160] for x_ in recent_user_texts()),
                                                         result_, min(THINKER_FIRST_S, 3.0)):
                        marks.setdefault("thinker_tok1", time.monotonic())
                        if cancelled():
                            break
                        buf_ += piece_
                        while True:
                            chunk_, buf_ = pop_sentence(buf_, first=len(spoken) == marks.get("hold", -1))
                            if chunk_ is None:
                                break
                            if not speak(chunk_):
                                return " ".join(out_) or None
                            out_.append(chunk_)
                except ThinkerSlow as exc_:
                    emit("ROUTE", f"thinker comparison skipped ({exc_}); the talker answers")
                    return None
                except Exception as exc_:
                    emit("ERROR", f"thinker comparison failed: {exc_!r}")
                    return " ".join(out_) or None
                if buf_.strip() and not cancelled():
                    speak(buf_)
                    out_.append(buf_.strip())
                emit("ROUTE", f"thinker compared the results: first token {marks.get('thinker_tok1', t0_) - t0_:.2f}s, "
                              f"done in {time.monotonic() - t0_:.1f}s")
                return " ".join(out_).strip() or None

            def day_turn(text_: str) -> bool:
                """Habits ('track my workout', 'did my workout') and feelings shared in passing. True when handled."""
                f_ = feeling_in(text_)
                if f_:
                    day_box.add_feeling(text_, *f_)
                    event(t="noted", text=f"Noted for your journal: {f_[0]}")
                    event(t="day", **day_box.snapshot())
                hit = day_box.habits.parse(text_) if len(text_.split()) <= 14 else None
                if not hit:
                    return False
                kind_, h_ = hit
                day_box.habit_event()
                event(t="habit", action=kind_, name=h_["name"])
                event(t="day", **day_box.snapshot())
                if kind_ == "add":
                    line_ = f"Tracking {h_['name'].lower()}, " + ("every day." if h_["per_week"] >= 7 else f"{h_['per_week']} times a week.")
                elif kind_ == "stop":
                    line_ = f"Stopped tracking {h_['name'].lower()}."
                else:
                    n_ = day_box.habits.streak(h_)
                    line_ = f"{h_['name']} done" + (f": {n_}-day streak." if n_ > 1 else ".")
                say_line(line_)
                recorder.add_text(line_, ASSISTANT_NAME["v"], new_line=True)
                messages.append({"role": "user", "content": text_})
                messages.append({"role": "assistant", "content": line_})
                set_state("listening")
                return True

            def assistant_turn(text_: str) -> bool:
                """Assistant mode: capture, confirm with one card, file. True when the turn was handled here."""
                lists_ = st.setdefault("asst_lists", list(asst.DEFAULT_LISTS))
                folders_ = asst.vault_folders(vault)

                def finish(line: str) -> bool:
                    say_line(line)
                    if first_audio is not None:
                        # v0.10.3: the filing path times itself too (it returns before the normal LATENCY line).
                        emit("LATENCY", f"end-of-speech to first audio {first_audio - t_end:.2f}s (filing"
                                        f"{', answer after tools at %.2fs' % (marks['answer_start'] - t_end) if 'answer_start' in marks else ''})")
                        emit("TIMING", f"route=assistant/filing first_audio_after_speech={first_audio - t_end:.2f}s "
                                       f"speech_rtf={perf['tts_s'] / max(perf['speech_s'], 1e-6):.2f} speech={perf['speech_s']:.1f}s "
                                       f"gaps={perf['gap_s']:.2f}s/{perf['gaps']} voice={voice} swap_used={swap_used_gb():.1f}GB")
                    recorder.add_text(line, "Juno", new_line=True)
                    messages.append({"role": "user", "content": text_})
                    messages.append({"role": "assistant", "content": line})
                    set_state("listening")
                    return True

                def propose(items_: list, said_: str) -> bool:
                    st["pending_file"], st["pending_file_text"] = items_, said_
                    summary_ = asst.plan_summary(items_)
                    event(t="file_plan", items=items_, summary=summary_)
                    trace("assistant", "Plan: " + summary_)
                    return finish(summary_ + " Shall I file them?")

                ck_ = asst.parse_checkin(text_)
                if ck_ is not None:
                    asst_mem.data.setdefault("checkins", {})[ck_[0]] = ck_[1]
                    asst_mem.save()
                    event(t="checkin", kind=ck_[0], time=ck_[1])
                    return finish(f"Done: your {'morning brief' if ck_[0] == 'brief' else 'wrap-up'} is now at {ck_[1]}.")
                pf_ = st.pop("pending_file", None)
                if pf_ is not None:
                    edit_ = st.pop("file_edit", None)
                    verdict_ = classify_reply(text_)
                    if verdict_ == "no" and len(re.findall(r"\w+", text_)) >= 4 and edit_ is None:
                        verdict_ = "unclear"   # "No, the oat milk goes in Shopping": a correction, not a cancel
                    if verdict_ == "no":
                        event(t="file_done", filed=[])
                        return finish("Okay, nothing filed.")
                    if verdict_ == "yes":
                        items_ = pf_
                        if isinstance(edit_, list):
                            # Edits from the card: keep known fields only, then fix destinations the same way.
                            items_ = asst.normalise({"items": edit_}, lists_, folders_)
                            for i_, it_ in enumerate(items_):
                                it_["id"] = int(edit_[i_].get("id", i_ + 1)) if i_ < len(edit_) else it_["id"]
                    else:
                        # A correction in words ("no, the invoice goes in Freelance"): plan again with it.
                        items_ = asst.extract(side_llm, f"{st.get('pending_file_text', '')}\n\nCorrection from the user: {text_}",
                                              lists_, folders_, asst_mem.rules)
                        for a_ in items_:
                            b_ = next((p_ for p_ in pf_ if p_["text"].lower() == a_["text"].lower()), None)
                            if b_ and (b_["destination"] != a_["destination"] or b_["kind"] != a_["kind"]):
                                trace("assistant", "Learned: " + asst_mem.learn(a_["text"], a_["kind"], a_["destination"]))
                        return propose(items_, st.get("pending_file_text", text_)) if items_ else finish("Okay, nothing to file then.")
                    for t_, k_, d_ in asst.corrections(pf_, items_):
                        trace("assistant", "Learned: " + asst_mem.learn(t_, k_, d_))
                    results_ = []
                    for it_ in items_:
                        name_, a_ = asst.tool_call(it_)
                        res_ = run_tool(name_, a_, "confirmed on the filing card")
                        results_.append((it_, res_))
                    try:
                        asst.log_filed(vault, results_, recorder.path)
                    except OSError as exc:
                        emit("ERROR", f"assistant log: {exc}")
                    ok_ = [it_ for it_, r_ in results_ if r_.get("ok")]
                    bad_ = [(it_, r_) for it_, r_ in results_ if not r_.get("ok")]
                    event(t="file_done", filed=[{**it_, "ok": bool(r_.get("ok")), "error": str(r_.get("error", ""))[:200]}
                                                for it_, r_ in results_])
                    line_ = f"Filed {len(ok_)} of {len(results_)}." if bad_ else ("Filed." if len(ok_) == 1 else f"Filed all {len(ok_)}.")
                    if bad_:
                        line_ += " Not filed: " + "; ".join(f"{it_['text']} ({str(r_.get('error', 'failed'))[:80]})" for it_, r_ in bad_[:3]) + "."
                    return finish(line_)
                if (asst.looks_like_question(text_) or NOT_FILING.search(text_) or is_writing_request(text_)
                        or not CAPTURE.search(text_)):
                    return False   # a question, a command, or nothing to capture: the normal reply handles it
                if not spoken and not args.chat:
                    # v0.10.3: working out what to file takes the talker ~3-4 s: say so at once instead of silence.
                    say_line("Got it.")
                    marks["hold"] = len(spoken)
                items_ = asst.extract(side_llm, text_, lists_, folders_, asst_mem.rules)
                if not items_:
                    return False
                if len(items_) >= 5:
                    return propose(items_, text_)   # a big brain dump: one look before filing
                # Obvious items are filed straight away, with Undo.
                results_ = []
                for it_ in items_:
                    name_, a_ = asst.tool_call(it_)
                    res_ = run_tool(name_, a_, "filed automatically (Undo offered)")
                    results_.append((it_, res_))
                    if res_.get("ok"):
                        day_box.add_filed(it_, it_["destination"] + (" · " + it_["when"].replace("T", " ") if it_.get("when") else ""))
                try:
                    asst.log_filed(vault, results_, recorder.path)
                except OSError:
                    pass
                undo_ = [{"text": it_["text"], "kind": it_["kind"], "tool": n_, "id": i_}
                         for it_, r_ in results_ if r_.get("ok")
                         for n_, i_ in [("reminder", (r_.get("reminder") or {}).get("id")), ("event", (r_.get("event") or {}).get("id"))] if i_]
                st["undo"] = undo_
                event(t="file_done", auto=True, undo=bool(undo_),
                      filed=[{**it_, "ok": bool(r_.get("ok")), "error": str(r_.get("error", ""))[:200]} for it_, r_ in results_])
                event(t="day", **day_box.snapshot())
                ok_ = [it_ for it_, r_ in results_ if r_.get("ok")]
                bad_ = [(it_, r_) for it_, r_ in results_ if not r_.get("ok")]
                line_ = "; ".join(f"{it_['text']}, {it_['destination']}" + (f" {asst._pretty(it_['when'])}" if it_.get("when") else "") for it_ in ok_)
                line_ = (f"Added: {line_}." if ok_ else "") + ((" Couldn't file " + ", ".join(it_["text"] for it_, _ in bad_) + ".") if bad_ else "")
                return finish(line_.strip())

            def generate(live: bool = True, check_claims: bool = False, check_sources: bool = False,
                         cap: int | None = None) -> tuple[str, list[dict]]:
                """Stream one assistant message; speak it sentence by sentence.
                Returns (text, tool_calls). Text after a <tool_call> tag is not spoken."""
                B = st.get("use")   # None: the talker; else the thinker or heavy brain for this turn
                if B == "thinker" and brains["thinker"] is None:
                    # v0.10.2: never wait ~30 s for an unloaded thinker: the talker answers, the thinker wakes later.
                    wake_thinker(messages)
                    trace("route", "The thinker is asleep: the talker answers now and the thinker wakes in the background")
                    st["use"] = B = None
                if B == "thinker":
                    # Only the name stays in st: a session holding the brain itself would keep it in memory.
                    B = thinker_ready(messages)
                    if B is None:
                        st["use"] = None
                if B is None:
                    lm_, tok_, draft_, cache_, tool_start_ = lm, tokenizer, draft, st["cache"], TOOL_START
                    # v0.10: a turn routed to the talker answers straight away (no reasoning first); Think first
                    # still applies to the talker when no thinker is set.
                    quick_ = bool(st.get("route") and st["route"]["route"] == "talker" and thinker_on())
                    msgs_, tools_, think_ = messages, tpl_tools(), think and not quick_
                else:
                    lm_, tok_, draft_, cache_, tool_start_ = B["lm"], B["tok"], B["draft"], B["cache"], B["tool_start"]
                    (msgs_, tools_), think_ = brain_messages(B, messages), st.get("think_req", False) and B["can_think"]
                prompt = list(tok_.apply_chat_template(
                    msgs_, tools=tools_, add_generation_prompt=True, tokenize=True,
                    enable_thinking=think_ and not act_req["on"]))   # a clear action needs no reasoning first
                pf_ = brief_st.get("spec_pf") if B is None else None
                if pf_ is not None:
                    brief_st["spec_pf"] = None
                    if _common(prompt, pf_["after"]) < len(pf_["after"]):
                        if pf_["snap"] is not None:
                            st["cache"] = shared["cache"] = cache_ = cache_restore(pf_["snap"])
                            st["cache_tokens"] = shared["tokens"] = list(pf_["before"])
                        emit("BRIEF", "early prefill not used: the turn's words changed")
                    else:
                        emit("BRIEF", f"early prefill used: {len(pf_['after'])} prompt tokens were ready")
                cached = st["cache_tokens"] if B is None else B["tokens"]
                common = 0
                for x, y in zip(cached, prompt):
                    if x != y:
                        break
                    common += 1
                common = min(common, len(prompt) - 1)
                if len(cached) > common:
                    if B is None:
                        # v0.18: exact for sliding-window caches too (Gemma), see talker_trim
                        common = talker_trim(cached, common)
                        st["cache"] = cache_ = shared["cache"]
                        st["cache_tokens"] = shared["tokens"] = cached[:common]
                    else:
                        common = brain_reset_to(B, common)
                        cache_ = B["cache"]
                if B is not None and B.get("sys_tokens"):
                    from mlx_lm.models.cache import can_trim_prompt_cache
                    sys_ = B["sys_tokens"]
                    end_sys = _common(prompt, sys_)    # the system part as this prompt renders it
                    if not can_trim_prompt_cache(cache_) and common < end_sys and end_sys >= len(sys_) - 8:
                        sys_ = prompt[:end_sys]
                        # Can't trim this cache: process the system part on its own and keep a snapshot
                        # there (and at the persona boundary), so later turns only redo the conversation.
                        for stop_ in [x_ for x_ in (min(B.get("split", 0), end_sys), end_sys) if x_ > common]:
                            for _ in stream_generate(lm_, tok_, prompt[common:stop_], max_tokens=1, draft_model=draft_,
                                                     prompt_cache=cache_):
                                pass
                            common = stop_
                            B["tokens"] = prompt[:common]
                            B["snaps"] = ([x_ for x_ in B.get("snaps", []) if len(x_[0]) < common
                                           and B["tokens"][:len(x_[0])] == x_[0]] + [(list(B["tokens"]), cache_snapshot(cache_))])[-2:]
                if B is not None and B["draft"] is None and len(prompt) - 1 - common > 384:
                    from mlx_lm.models.cache import can_trim_prompt_cache
                    # v0.10.2: read a long prompt in 384-token steps, so a newer turn can cut in and a prompt that
                    # would keep the listener waiting past THINKER_FIRST_S goes to the talker instead. What was
                    # read stays cached and the rest is read in the background (warm for the next thinker turn).
                    t_pf = time.monotonic()
                    n_pf = len(prompt) - 1 - common
                    while common < len(prompt) - 1 and not cancelled():
                        end_ = min(len(prompt) - 1, common + 384)
                        lm_(mx.array([prompt[common:end_]]), cache=cache_)
                        eval_cache(cache_)
                        common = end_
                        B["tokens"] = prompt[:common]
                        el_ = time.monotonic() - t_pf
                        done_ = n_pf - (len(prompt) - 1 - common)
                        if common < len(prompt) - 1 and el_ + (len(prompt) - 1 - common) * el_ / done_ > THINKER_FIRST_S:
                            est_ = el_ * n_pf / done_
                            emit("ROUTE", f"thinker too slow: {n_pf} new prompt tokens would take ~{est_:.0f}s "
                                          f"(limit {THINKER_FIRST_S:g}s); the talker answers")
                            trace("route", f"The thinker would need ~{est_:.0f} s to read this; the talker answers now")
                            perf["new_tokens"] += done_
                            prefill_later(B, prompt[:-1])
                            st["use"] = None
                            return generate(live, check_claims, check_sources, cap)
                    if cancelled():
                        return "", []
                    if not can_trim_prompt_cache(cache_) and B.get("sys_tokens"):
                        # Keep the state at the end of this prompt (see below): the next round shares it exactly.
                        keep_ = [x_ for x_ in B.get("snaps", []) if B["tokens"][:len(x_[0])] == x_[0]]
                        base_ = [x_ for x_ in keep_ if len(x_[0]) <= len(B["sys_tokens"])][-2:]
                        B["snaps"] = base_ + [(list(B["tokens"]), cache_snapshot(cache_))]
                if B is not None and B.get("sys_tokens"):
                    from mlx_lm.models.cache import can_trim_prompt_cache
                    sys_ = B["sys_tokens"]
                    if not can_trim_prompt_cache(cache_) and len(prompt) - common > 64:
                        # Also keep the state at the end of this prompt: the next turn (or the next tool
                        # round) shares it exactly, so only the new messages are processed then.
                        for _ in stream_generate(lm_, tok_, prompt[common:-1], max_tokens=1, draft_model=draft_,
                                                 prompt_cache=cache_):
                            pass
                        common = len(prompt) - 1
                        B["tokens"] = prompt[:common]
                        keep_ = [x_ for x_ in B.get("snaps", []) if B["tokens"][:len(x_[0])] == x_[0]]
                        base_ = [x_ for x_ in keep_ if len(x_[0]) <= len(sys_)][-2:]   # system and persona states
                        B["snaps"] = base_ + [(list(B["tokens"]), cache_snapshot(cache_))]
                if B is None and draft_ is None and len(prompt) - 1 > common:
                    from mlx_lm.models.cache import can_trim_prompt_cache
                    if not can_trim_prompt_cache(cache_):
                        # v0.18: read the prompt up to its last token, then snapshot the sliding-window layers there,
                        # so the next turn can trim back to this point exactly (a few ms; same reading work).
                        for a_ in range(common, len(prompt) - 1, 512):
                            lm_(mx.array([prompt[a_:min(a_ + 512, len(prompt) - 1)]]), cache=cache_)
                            eval_cache(cache_)
                        perf["new_tokens"] += len(prompt) - 1 - common
                        common = len(prompt) - 1
                        st["cache_tokens"] = shared["tokens"] = prompt[:common]
                        talker_snap(prompt[:common])
                feed = prompt[common:]
                perf["new_tokens"] += len(feed)
                sampler = make_sampler(temp=st.get("temp", args.temp), top_p=0.9)
                full = ""
                buf = ""
                # v0.11.1: a bare Markdown table or checklist in a spoken reply goes to the screen, never the voice.
                screen_ = None if args.chat else ScreenSplitter()

                def priv_(s_: str) -> bool:
                    # Stating the calendar, reminders or files is fine once a tool that reads them ran this turn.
                    return claims_private(s_) and not st.get("private_ran")

                def to_screen(pairs_: list) -> None:
                    for k_, b_ in pairs_:
                        if check_sources and priv_(b_):
                            guard["source"] = "private"
                            continue
                        show_block(k_ + "\n" + b_)
                in_think = False
                in_tool = False
                t0 = time.monotonic()
                tts_before = perf["tts_s"]
                segments = [feed]
                think_tokens = 0
                # A quick turn that starts reasoning anyway (Gemma can) is cut short: ~2 s, not ~10 s.
                budget_ = args.think_budget if (B is not None or think_) else 48
                think_line = [""]
                drafting = [False]
                think_buf: list[str] = []
                think_id = time.monotonic_ns()   # v0.17.1: one reasoning row per generation in the app
                think_flush = [time.monotonic()]
                while segments:
                    seg = segments.pop(0)
                    for resp in stream_generate(lm_, tok_, seg, max_tokens=cap or args.max_tokens, draft_model=draft_,
                                                sampler=sampler, prompt_cache=cache_):
                        perf["tokens"] += 1
                        marks.setdefault("tok1", time.monotonic())
                        if "tool_end" in marks and "r2_tok1" not in marks:
                            marks["r2_tok1"] = time.monotonic()
                            marks["r2_prompt"] = len(seg)
                        full += resp.text
                        if cancelled():
                            break
                        if in_tool:
                            continue
                        piece = resp.text
                        if in_think and not any(c in piece for c in THINK_CLOSE):
                            think_tokens += 1
                            if think_tokens >= budget_:
                                # Thinking budget used up: close the reasoning and make it answer.
                                close = ("\n\nThat's enough thinking; answer now.\n"
                                         + ("<channel|>" if "<|channel>" in full else "</think>\n\n"))
                                full += close
                                marks["think_s"] = marks.get("think_s", 0.0) + time.monotonic() - marks.get("think_start", time.monotonic())
                                in_think = False
                                segments.append(tok_.encode(close, add_special_tokens=False))
                                break
                        if any(o in piece for o in THINK_OPEN) or (piece.strip() == "thought" and full.endswith("<|channel>thought")):
                            in_think = True
                            marks.setdefault("think_start", time.monotonic())
                        if in_think and live and not spoken and not marks.get("filler") and \
                                time.monotonic() - marks.get("think_start", time.monotonic()) > 1.2:
                            marks["filler"] = True
                            speak("Let me think.")
                        if in_think and any(c in piece for c in THINK_CLOSE):
                            marks["think_s"] = marks.get("think_s", 0.0) + time.monotonic() - marks.get("think_start", time.monotonic())
                        if in_think:
                            closer = next((c for c in THINK_CLOSE if c in piece), None)
                            thought = piece.split(closer, 1)[0] if closer else piece
                            for o_ in THINK_OPEN:
                                thought = thought.replace(o_, "")
                            think_buf.append(thought)
                            think_line[0] += thought
                            while "\n" in think_line[0]:
                                line_, think_line[0] = think_line[0].split("\n", 1)
                                for h_ in thought_headings(line_):
                                    heading(h_)
                            if closer or time.monotonic() - think_flush[0] > 0.15:
                                think_text.append("".join(think_buf))
                                think_buf.clear()
                                # v0.17.1: the whole reasoning so far, cleaned of tags and drafted calls (a tag
                                # can span chunks, so the cleaning runs on all of it); the app replaces its row.
                                if (clean_ := clean_thought("".join(think_text))):
                                    event(t="thought", text=clean_, replace=True, id=think_id)
                                think_flush[0] = time.monotonic()
                            if closer:
                                in_think = False
                                piece = piece.split(closer, 1)[1]
                            else:
                                continue
                        if screen_ is not None and live:
                            piece, scr_ = screen_.feed(piece)
                            to_screen(scr_)
                        buf += piece
                        if not drafting[0] and piece.strip() and (B is not None or "tool_end" in marks) and tool_start_ not in buf + piece:
                            drafting[0] = True
                            heading("Drafting the reply")
                        if tool_start_ in buf:
                            buf, _ = buf.split(tool_start_, 1)
                            in_tool = True
                        # Display blocks: everything between ``` fences goes to the screen, not the voice.
                        while live and (disp["on"] or "```" in buf):
                            if not disp["on"]:
                                before, buf = buf.split("```", 1)
                                if before.strip():
                                    speak(before)
                                disp.update(on=True, text="")
                            if "```" in buf:
                                inner, buf = buf.split("```", 1)
                                if check_sources and priv_(disp["text"] + inner):
                                    guard["source"] = "private"   # a made-up calendar/mail record: never show it
                                    live = False
                                    disp["on"] = False
                                    break
                                show_block(disp["text"] + inner)
                                disp["on"] = False
                            else:
                                disp["text"] += buf
                                buf = ""
                                break
                        if buf.endswith("`"):
                            continue  # maybe the start of a fence: wait for more
                        if not live:
                            continue
                        if args.chat:
                            # Typed chat: keep the Markdown (lists, headings, bold) and the line breaks; send whole
                            # lines (or long runs) so the guards still see complete sentences first.
                            cut = buf.rfind("\n") + 1 or (len(buf) if len(buf) > 160 and buf.endswith(" ") else 0)
                            if cut:
                                seg, buf = buf[:cut], buf[cut:]
                                if args.tools and looks_like_tool_text(seg):
                                    live = False
                                    continue
                                if check_claims and act_req["on"] and announces_plan(seg):
                                    guard["plan"] = True
                                    live = False
                                    continue
                                if check_sources and (claims_source(seg) or priv_(seg)):
                                    guard["source"] = "private" if priv_(seg) else True
                                    live = False
                                    continue
                                send_text(seg)
                            continue
                        while True:
                            # v0.10.3: when the speaker has under ~1.2 s left to play, the next clause goes out as soon
                            # as it ends (a comma is enough), instead of waiting for a long sentence to finish.
                            low_ = bool(spoken) and st["play_until"] - time.monotonic() < 1.2
                            chunk, buf = pop_sentence(buf, first=not spoken or len(spoken) == marks.get("hold", -1) or low_)
                            if chunk is None:
                                break
                            if args.tools and looks_like_tool_text(chunk):
                                live = False  # a tool call written as text: parse it, never speak it
                                break
                            if check_claims and act_req["on"] and announces_plan(chunk):
                                # "I'll open ..." with no tool call yet: don't voice the plan; act instead.
                                guard["plan"] = True
                                live = False
                                break
                            if check_claims and claims_action(chunk):
                                # Would claim an action that no tool performed: stop speaking here.
                                guard["hit"] = True
                                live = False
                                break
                            if check_sources and (claims_source(chunk) or priv_(chunk)):
                                # Would cite a search or reading, or the user's calendar/files, that no tool gave: stop here.
                                guard["source"] = "private" if priv_(chunk) else True
                                live = False
                                break
                            if not speak(chunk):
                                break
                        if cancelled():
                            break
                    if cancelled():
                        break
                if live and disp["on"] and not cancelled():
                    # v0.12.1: the reply ran out of tokens inside a ``` block (a spoken lead, then a long table): it
                    # used to be dropped, so nothing showed. Show what was written; a cut table keeps its whole rows.
                    part_ = (disp["text"] + buf).rstrip("`")
                    buf = ""
                    disp["on"] = False
                    lines_ = part_.rstrip().split("\n")
                    if len(lines_) > 2 and lines_[-1].lstrip().startswith("|") and not lines_[-1].rstrip().endswith("|"):
                        lines_ = lines_[:-1]
                    if not (check_sources and priv_(part_)):
                        emit("FORMAT", f"block cut off at the token limit: shown anyway ({len(part_)} characters)")
                        show_block("\n".join(lines_))
                if screen_ is not None and live and not cancelled():
                    rest_, scr_ = screen_.feed("", final=True)
                    to_screen(scr_)
                    if not in_tool:
                        buf += rest_
                if live and args.chat and not cancelled() and buf.strip():
                    if not (args.tools and looks_like_tool_text(buf)) and not (check_claims and act_req["on"] and announces_plan(buf)):
                        send_text(buf)
                    buf = ""
                if live and not cancelled() and buf.strip():
                    if args.tools and looks_like_tool_text(buf):
                        pass
                    elif check_claims and claims_action(buf):
                        guard["hit"] = True
                    elif check_sources and (claims_source(buf) or priv_(buf)):
                        guard["source"] = "private" if priv_(buf) else True
                    else:
                        speak(buf)
                perf["llm_s"] += (time.monotonic() - t0) - (perf["tts_s"] - tts_before)
                offset = cache_offset(cache_)
                gen_tokens = tok_.encode(full, add_special_tokens=False) if full else []
                if B is None:
                    st["cache_tokens"] = (prompt + gen_tokens)[:offset] if offset is not None else []
                    if offset is None:
                        st["cache"] = shared["cache"] = new_cache()
                    shared["tokens"] = st["cache_tokens"]
                else:
                    B["tokens"] = (prompt + gen_tokens)[:offset] if offset is not None else []
                    if offset is None:
                        B["cache"] = make_prompt_cache(B["lm"]) + (make_prompt_cache(B["draft"]) if B["draft"] is not None else [])
                if think_buf:
                    think_text.append("".join(think_buf))
                    if (clean_ := clean_thought("".join(think_text))):
                        event(t="thought", text=clean_, replace=True, id=think_id)
                if think_text and (clean_ := clean_thought("".join(think_text))):
                    recorder.thinking.append((time.strftime("%H:%M:%S"), "reasoning", clean_[:4000]))
                think_text.clear()
                if env("DEBUG_GEN") == "1":
                    emit("GEN", repr(full[:400]))
                # Parse calls from the answer only: a call drafted inside the reasoning is not a call.
                answer = re.sub(r"<think>.*?</think>|<\|channel>.*?<channel\|>", "", full, flags=re.S)
                calls = parse_tool_calls(answer) or (parse_tool_calls(full) if tool_start_ in full else [])
                text = answer
                text = strip_internal(re.sub(r"<\|?[a-z_\"]+\|?>", "", text.split(tool_start_, 1)[0])).strip()
                return text, calls

            def tool_message(payload: dict) -> dict:
                return {"role": "tool", "content": json.dumps(payload, ensure_ascii=False)[:4000]}

            try:
                t_stt = time.monotonic()
                early_ = heard() if heard is not None and typed is None else None
                text = typed if typed is not None else (early_ or transcribe(audio))
                stt_ms = (time.monotonic() - t_stt) * 1000
                marks["stt_done"] = time.monotonic()
                if text and cancelled() and typed is None:
                    # v0.10.2: a newer turn (often a fragment, "uh", "hello?") started before this one was answered.
                    # Keep what was said: the newer turn answers both instead of dropping this request.
                    carry_keep(text)
                    emit("TURN", f"carried forward (a newer turn started): text={text!r}")
                    return
                if not text or cancelled():
                    emit("TURN", f"skipped: text={text!r} cancelled={cancelled()}")
                    set_state("listening")
                    return
                if (carried_ := carry_take()):
                    emit("TURN", f"joined with the unanswered earlier words: {carried_!r} + {text!r}")
                    text = f"{carried_} {text}"
                if re.search(r"^\W*(let'?s )?(start )?(a )?(new (topic|conversation|chat)|start (over|fresh)|fresh start)\W*$", text, re.I):
                    # The app ends this conversation and starts a fresh one (a new note).
                    recorder.add_text(text, "You", new_line=True)
                    trace("conversation", "New topic: starting a new conversation")
                    event(t="new_topic")
                    set_state("listening")
                    return
                if not assistant_mode and re.search(r"^\W*(ok(ay)?,? |hey juno,? |juno,? )?(please )?(switch to |go to |open |start |enter )?"
                                                    r"(the )?assistant( mode)?\W*$", text, re.I):
                    recorder.add_text(text, "You", new_line=True)
                    event(t="assistant_mode")
                    trace("conversation", "Switching to Assistant mode")
                    set_state("listening")
                    return
                if (new_speed := parse_speed(text, speed_box["v"])) is not None:
                    recorder.add_text(text, "You", new_line=True)
                    speed_box["v"] = new_speed
                    try:
                        speed_file.parent.mkdir(parents=True, exist_ok=True)
                        speed_file.write_text(json.dumps({"speed": new_speed}))
                    except OSError:
                        pass
                    event(t="speed", value=new_speed)
                    trace("voice", f"Speech speed {new_speed:g}x")
                    msg_ = "Back to normal speed." if new_speed == 1.0 else f"Okay, {new_speed:g} times speed."
                    if not args.chat:
                        speak(msg_)
                    else:
                        send_text(msg_)
                    recorder.add_text(msg_, "Juno", new_line=True)
                    set_state("listening")
                    return
                extra_ctx = ""
                if image:
                    # An attached image (Chat): the vision model describes it for this turn; the file stays local.
                    set_state("checking")
                    try:
                        seen = vision.describe(image, text or "Describe this image.", context="An image the user attached in chat.")
                        extra_ctx = f"\n\n(The user attached an image. What it shows: {seen.get('summary', '')})"
                        trace("result", f"image: {seen.get('summary', '')[:200]}")
                    except Exception as exc:
                        extra_ctx = f"\n\n(The user attached an image, but it couldn't be read: {exc})"
                internal = text.startswith("(Screen watch:")   # a nudge from Live Screen, not something you said
                if not internal:
                    send(5, text.encode())
                    trace("heard", text)
                    spoke_at = (t_end - (audio.shape[0] / STT_RATE if audio is not None else 0)) - recorder.start_mono
                    recorder.add_segment(spoke_at, "You", text)
                else:
                    trace("screen", text.strip("()"))

                if not internal and day_turn(text):
                    return
                # v0.11.1: "in a table", "tabular format", "draw a flowchart": say so in the turn, so the model shows it
                # (it used to answer "I can't present a tabular format in this chat") and speaks one line about it.
                st["want_format"] = None if internal or text.startswith("(") else wants_format(text)
                if st["want_format"]:
                    extra_ctx += format_note(st["want_format"], bool(args.chat))
                    trace("route", f"You asked for a {st['want_format']}: shown on screen")
                    emit("FORMAT", f"asked for a {st['want_format']}: {text[:100]!r}")
                elif not internal and not args.chat and not text.startswith("(") and wants_depth(text):
                    # v0.12.1: depth in voice: a short spoken summary and the full answer on screen (the small talker
                    # otherwise reads a long numbered list aloud, and nothing is shown).
                    extra_ctx += depth_note()
                    st["want_depth"] = True
                    trace("route", "You asked for depth: a short spoken summary, the full answer on screen")
                    emit("FORMAT", f"asked for depth: {text[:100]!r}")
                if not internal and "?" not in text and len(text.split()) <= 25 and feeling_in(text):
                    # Just sharing a feeling: no lookups, no facts; a short, warm reply in its own words.
                    extra_ctx += ("\n\n(They're telling you how they feel. Reply warmly in one or two sentences, "
                                  "in your own words. Don't search, look anything up or give facts.)")
                if not internal and assistant_turn(text):
                    return
                # v0.10: "think harder" on its own re-asks the last question, this time with the thinker.
                if not internal and override_only(text) and st.get("last_q"):
                    trace("route", f"Thinking harder about: {st['last_q'][:120]}")
                    text = f"Think it through carefully and answer my last question again: {st['last_q']}"
                elif not internal and not text.startswith("("):
                    st["last_q"] = text
                asked = st.pop("pending_choice", None)
                if asked is not None:
                    opts = asked["options"]
                    idx = asked.get("clicked")
                    idx = idx if idx is not None else match_choice(text, opts)
                    if idx is None and not asked.get("allow_other"):
                        # Not an answer: treat it as a new request, and tell the model the question went unanswered.
                        event(t="choice_done", index=-1)
                        messages.append(tool_message({"user_said": text, "answered": False}))
                    else:
                        chosen = opts[idx] if idx is not None else text
                        res_ = {"user_said": text, "chosen": chosen, "index": (idx + 1) if idx is not None else None}
                        correct = None
                        if asked.get("quiz") and isinstance(asked.get("correct"), int):
                            correct = idx is not None and idx + 1 == asked["correct"]
                            res_["correct"] = correct
                            res_["right_answer"] = opts[asked["correct"] - 1] if 0 < asked["correct"] <= len(opts) else None
                        event(t="choice_done", index=idx if idx is not None else -1, correct=correct, chosen=str(chosen)[:200],
                              explanation=str(asked.get("explanation") or "")[:300])
                        recorder.choices.append((asked["question"], opts, chosen, correct))
                        trace("result", f"choice: {chosen}" + ("" if correct is None else (" (correct)" if correct else " (wrong)")))
                        messages.append(tool_message(res_))
                        text = f"(Answered: {chosen})"
                        messages.append({"role": "user", "content": "(I answered the question above.)"})
                        asked = "done"
                pending = st.pop("pending", None) if asked != "done" else None
                confirmed_ok = False
                cloud_go = local_go = False
                last_result: dict = {}
                if (pc_ := st.pop("pending_cloud", None)) is not None and pending is None:
                    v_ = classify_reply(text)
                    event(t="confirm_done", answer=v_)
                    if v_ in ("yes", "no"):
                        cloud_go, local_go = v_ == "yes", v_ == "no"
                        messages.append({"role": "user", "content": f"{text} ({'use ' + pc_ if cloud_go else 'answer here on the Mac'})"})
                        trace("cloud", f"{pc_}: {'yes' if cloud_go else 'no, answered locally'}")
                if cloud_go or local_go:
                    pass
                elif pending is not None:
                    verdict = classify_reply(text)
                    event(t="confirm_done", answer=verdict)
                    if verdict == "yes":
                        result = run_tool(pending["name"], pending["args"], f'confirmed ("{text}")')
                        confirmed_ok = bool(result.get("ok"))
                        last_result["r"] = result
                        messages.append(tool_message({"user_said": text, "confirmed": True, "result": result}))
                    else:
                        recorder.tool_log.append({"time": time.strftime("%H:%M:%S"), "tool": pending["name"],
                                                  "args": {k: v for k, v in pending["args"].items() if not k.startswith("_")},
                                                  "confirm": f'declined ("{text}")' if verdict == "no" else f'not confirmed ("{text}")',
                                                  "result": "not run"})
                        emit("TOOLCALL", f"{pending['name']} declined by user: {text}")
                        messages.append(tool_message({"user_said": text, "confirmed": False,
                                                      "result": "Not run. Nothing was changed."}))
                        if verdict == "unclear":
                            # They moved on to something else: handle it as a new request.
                            messages.append({"role": "user", "content": noted(text, with_recall(text, speak), internal) + extra_ctx})
                else:
                    messages.append({"role": "user", "content": noted(text, with_recall(text, speak), internal) + extra_ctx})

                t_llm = time.monotonic()
                said_parts: list[str] = []
                used_tool = False
                st["private_ran"] = False
                nudged = False
                src_nudged = False
                plan_nudged = False
                shown_nudged = False
                net_nudged = False
                choice_fix = None   # v0.14.1: a choice asked in speech, being turned into an ask_choice card (quietly)
                act_req["on"] = bool(args.tools and ACT_ASK.search(text or ""))
                acted = confirmed_ok
                st["use"] = None
                st["route"] = None
                st["heading"] = None
                brief_deep = False
                if not thinker_on():
                    st.pop("lens_on", None)
                if not internal:
                    # v0.10 orchestrator: classify first (rules, then one talker pass when unclear), then route.
                    # Simple facts, chit-chat, quick actions, Reminders and Calendar: the talker alone; the
                    # thinker is not loaded or woken. Reasoning, research, planning, long writing: the thinker.
                    pin_ = route_pin["v"]
                    if pin_ in ("talker", "thinker"):
                        route_ = {"route": pin_, "kind": "setting", "why": "pinned in the Model panel", "by": "setting", "ms": 0.0, "p": None}
                    else:
                        # v0.18 brief mode: rules only (no talker pass: the talker answers anyway).
                        route_ = orch_classify(text, act_req["on"], None if BRIEF_MODE else (talker_judge if thinker_on() else None))
                    lens_ = st.pop("lens_on", None)
                    if lens_ and route_["route"] == "talker" and not act_req["on"] and pin_ in ("auto", "heavy"):
                        route_.update(route="thinker", why=f"the {lens_} lens")
                    if BRIEF_MODE and pin_ == "auto" and not args.chat:
                        # v0.18: the talker answers every turn. A hard request (think harder, research, planning, long
                        # writing) becomes an announced task: one spoken line, then the cloud brain does the work and
                        # Juno speaks the result. Offline or with the cloud off, the local thinker takes it, as before.
                        deep_ = route_["route"] == "thinker"
                        if deep_ and not act_req["on"] and heavy_cloud is not None and cloud_brief_ok():
                            brief_deep = True
                            route_.update(route="talker", why=route_["why"] + f"; a {cloud_name} task")
                        elif not (deep_ and not act_req["on"] and thinker_on()):
                            route_.update(route="talker")
                    who_ = route_["route"] if thinker_on() else "talker"
                    why_ = route_["why"] if thinker_on() else route_["why"] + " (no thinker set)"
                    st["route"] = dict(route_, route=who_)
                    emit("ROUTE", f"{who_} kind={route_['kind']} by={route_['by']} ms={route_['ms']:.0f}"
                                  f"{' p_think=%.2f' % route_['p'] if route_['p'] is not None else ''} ({why_}): {text[:100]!r}")
                    trace("route", f"{'Thinker' if who_ == 'thinker' else 'Talker'}: {route_['kind']}, {why_} "
                                   f"({route_['ms']:.0f} ms{', by the talker' if route_['by'] == 'talker' else ''})")
                    event(t="brain", who=who_, why=why_, kind=route_["kind"], ms=route_["ms"])
                    if (who_ == "thinker" and brains["thinker"] is None and thinker_ctl["unloaded"]
                            and thinker_ctl.get("wake_s", 99.0) <= THINKER_RELOAD_S and not act_req["on"]):
                        # v0.12.1: unloaded after idle, but it came back quickly last time (~5 s from the disk cache):
                        # a question that needs depth waits for it (the spoken "Let me think" line covers the wait)
                        # instead of getting the small talker's short answer.
                        st["use"] = "thinker"
                        heading("Thinking it through")
                        trace("route", f"The thinker reloads for this (~{thinker_ctl['wake_s']:.0f} s last time)")
                        emit("ROUTE", f"thinker unloaded: reloading for this turn (last wake {thinker_ctl['wake_s']:.1f}s)")
                    elif who_ == "thinker" and brains["thinker"] is None:
                        # v0.10.2: asleep (unloaded after 5 min idle): waking it takes ~30 s, so the talker answers
                        # this turn and the thinker wakes in the background for the next one.
                        wake_thinker(messages)
                        st["route"]["why"] = why_ + "; the thinker is asleep, so the talker answers and it wakes"
                        trace("route", "The thinker is asleep: the talker answers now and the thinker wakes in the background")
                        emit("ROUTE", "thinker asleep: the talker answers this turn; waking the thinker in the background")
                    elif who_ == "thinker":
                        st["use"] = "thinker"
                        heading("Thinking it through")
                ask_cloud = ""
                if heavy_cloud is not None and not internal:
                    hv_, named_ = wants_heavy(text) if not (cloud_go or local_go) else (False, False)
                    if route_pin["v"] == "heavy" and not act_req["on"] and not local_go:
                        st["use"] = "cloud"   # v0.15: pinned in the Model panel (the owner agreed there); actions stay local
                    elif cloud_go or (hv_ and named_):
                        st["use"] = "cloud"
                    elif local_go:
                        st["use"] = "thinker" if thinker_on() else None
                    elif hv_ and not act_req["on"]:
                        ask_cloud = cloud_name
                    if (brief_deep or ask_cloud) and BRIEF_MODE and cloud_brief_ok() and not local_go:
                        st["use"], ask_cloud = "cloud", ""   # v0.18: allowed with the cloud notes; announced, not asked
                        heading(f"Working on it with {cloud_name}")

                def say(text_: str) -> None:
                    before_ = len(spoken)
                    text_, blocks_ = extract_blocks(text_)
                    for k_, b_ in blocks_:
                        show_block(k_ + "\n" + b_)
                    rest = text_
                    while True:
                        chunk, rest = pop_sentence(rest, first=not spoken)
                        if chunk is None or not speak(chunk):
                            break
                    if rest.strip() and not cancelled():
                        speak(rest)
                    said_parts.extend(spoken[before_:])

                def recent_user_texts(n_: int = 3) -> list[str]:
                    out_ = []
                    for m_ in reversed(messages[:-1]):
                        c_ = m_.get("content")
                        if m_["role"] == "user" and isinstance(c_, str) and not c_.startswith("("):
                            out_.append(c_.split("\n\n(")[0].strip())
                            if len(out_) >= n_:
                                break
                    return list(reversed(out_))

                # v0.10.2: a request for current or outside information (prices, deals, news, "check online") is a
                # web turn: a short "checking" line at once, then a real web_search (the talker writes the query
                # from the conversation; if it doesn't, the query is built from the request), then the answer from
                # the results. Web access is always allowed: no "should I connect?".
                web_turn = bool(not internal and args.tools and net.online and st["use"] is None and not ask_cloud
                                and (st.get("route") or {}).get("kind") == "web")
                st["want_figures"] = bool(args.tools and wants_figures(text))
                webstat = {"calls": 0, "forced": "", "synth": "talker", "sources": 0}
                if web_turn:
                    if messages and messages[-1]["role"] == "user":
                        messages[-1]["content"] += (
                            "\n\n(Web request: call web_search NOW with a short search query built from this request and "
                            "the conversation so far (the product, place and constraints that matter). Write nothing before "
                            "the call. Never ask whether to connect or search: web access is always allowed. After the "
                            "results, answer in a few spoken sentences with the concrete names, prices and figures the "
                            "results give, and name one or two sites by their plain name (Finder, not finder.com.au). Don't "
                            "tell the user to go and check the sites themselves unless the results have no figures at all.)")
                        if st.get("want_format"):
                            messages[-1]["content"] += (" (They asked for a " + st["want_format"] + ": after the spoken "
                                                        "line, put the names and figures in it on screen, as asked above.)")
                    heading("Searching the web")
                    say(web_ack(text))
                    marks["ack"] = time.monotonic()
                    marks["hold"] = len(spoken)
                if (switched := st.pop("announce", None)):
                    say(f"Switched to {switched}.")
                if st["use"] is not None and not args.chat and not act_req["on"] and not ask_cloud:
                    # The talker keeps the conversation going while the thinker works.
                    say(("Let me dig into that.", "Good question; give me a moment.", "Let me think that through.")[len(st["latencies"]) % 3])
                    marks["filler"] = True
                    marks["hold"] = len(spoken)
                rounds = 8
                if ask_cloud:
                    # Local by default: ask before anything goes to the cloud.
                    q_ = (f"This looks like a big one. Should I use {ask_cloud} for it? Only your question and this "
                          f"conversation go to {'Anthropic' if ask_cloud == 'Claude' else 'Google'}.")
                    st["pending_cloud"] = ask_cloud
                    event(t="confirm", tool="cloud", text=q_)
                    say(q_)
                    messages.append({"role": "assistant", "content": q_})
                    rounds = 0
                elif st["use"] == "cloud":
                    if cloud_answer(messages, say, send_text, speak, cancelled, persona, trace, show_block, event):
                        rounds = 0
                    else:
                        st["use"] = "thinker" if thinker_on() else None
                queued: list[dict] = []   # further tool calls from the same reply, run in order
                if args.tools and (read_ := read_url_request(text)):
                    # "Read/summarise <link>": read it first instead of answering from memory.
                    queued.append({"name": "read_page", "arguments": {"urls": read_}})
                    emit("TOOLCALL", f"read request with a link: read_page {read_}")
                for _round in range(rounds):  # at most a few tool calls per turn
                    # The first answer streams live for speed. After a tool has run, the follow-up is
                    # checked before it is spoken, so a claim that something was done can be caught.
                    # Stream live; when no action has run yet, each sentence is checked before it is
                    # spoken so a claim like "I've closed it" can't be voiced without a tool call.
                    guard["hit"] = False
                    guard["source"] = False
                    guard["plan"] = False
                    before = len(spoken)
                    if queued:
                        reply_text, calls = "", [queued.pop(0)]
                    elif choice_fix is not None:
                        # The question was already spoken: this pass only writes the ask_choice call, nothing is said.
                        reply_text, calls = generate(False, cap=200)
                        del messages[-2:]   # the spoken reply and the note: the call goes back on the reply itself
                        if not calls or calls[0]["name"] != "ask_choice":
                            emit("TOOLCALL", f"choice asked in speech: no ask_choice on the follow-up ({reply_text[:80]!r})")
                            trace("act", "Asked a choice in words; no option card this time")
                            messages.append({"role": "assistant", "content": choice_fix})
                            break
                        reply_text, calls = choice_fix, calls[:1]
                        emit("TOOLCALL", "choice asked in speech: shown as an option card")
                    elif web_turn and not webstat["calls"] and _round == 0:
                        # The talker only writes the search call here (nothing is spoken; the "checking" line was).
                        reply_text, calls = generate(False, cap=96)
                        calls = merge_calls(calls) if len(calls) > 1 else calls
                        if not any(c_["name"] in WEB_SEARCHY for c_ in calls):
                            q_ = web_query(text, recent_user_texts())
                            webstat["forced"] = "no call from the talker"
                            emit("TOOLCALL", f"web turn: the talker wrote no search ({reply_text[:100]!r}); searching for {q_!r}")
                            reply_text, calls = "", [{"name": "web_search", "arguments": {"query": q_}}]
                        if len(calls) > 1:
                            queued = calls[1:]
                    else:
                        reply_text, calls = generate(True, check_claims=bool(args.tools and not acted),
                                                     check_sources=bool(args.tools and not webstat["calls"]))
                        if len(calls) > 1:
                            calls = merge_calls(calls)
                            queued = calls[1:]
                            emit("TOOLCALL", f"{len(calls)} tool calls in one reply: " + ", ".join(c["name"] for c in calls))
                    live = True
                    said_parts += spoken[before:]
                    if cancelled():
                        break
                    if calls:
                        if not live and reply_text and not guard.get("plan"):
                            say(reply_text)
                    elif (used_tool or confirmed_ok) and not reply_text.strip() and len(spoken) == before and last_result.get("r"):
                        # Some brains (Gemma E4B) end with nothing after a tool: say what it did, briefly.
                        r_ = last_result["r"]
                        line_ = (str(r_.get("summary") or "").strip() or "Done.") if r_.get("ok") else \
                            ("That didn't work: " + str(r_.get("error") or "something went wrong").strip())
                        line_ = line_ if line_.endswith((".", "!", "?")) else line_ + "."
                        say(line_)
                        messages.append({"role": "assistant", "content": line_})
                        break
                    else:
                        if guard["source"] and src_nudged:
                            # v0.10.2: a second claim of a search or source with no web tool: search for real.
                            if guard["source"] != "private" and args.tools and net.online and not webstat["forced"]:
                                q_ = web_query(text, recent_user_texts())
                                webstat["forced"] = "claimed a source twice without a tool"
                                emit("TOOLCALL", f"cited a source again without a tool: searching for real ({q_!r})")
                                queued.append({"name": "web_search", "arguments": {"query": q_}})
                                continue
                            emit("TOOLCALL", "still claimed a source without a tool: said so honestly")
                            say("I haven't actually checked that, so I can't point to a source.")
                            break
                        if guard["source"] and not src_nudged:
                            src_nudged = True
                            private = guard["source"] == "private"
                            emit("TOOLCALL", f"nudge: {'stated private data' if private else 'cited a source'} without a tool: {reply_text[:120]!r}")
                            messages.append({"role": "assistant", "content": reply_text})
                            messages.append({"role": "user", "content": PRIVATE_NUDGE if private else SOURCE_NUDGE})
                            continue
                        # "I can't access the internet" while online and before any search: search instead.
                        if args.tools and net.online and not net_nudged and not used_tool and net_denial(reply_text):
                            net_nudged = True
                            emit("TOOLCALL", f"nudge: said there is no internet while online: {reply_text[:120]!r}")
                            messages.append({"role": "assistant", "content": reply_text})
                            messages.append({"role": "user", "content": NET_NUDGE})
                            continue
                        # v0.11.1: "I've put a table on screen" and nothing else (the small talker stops after the line):
                        # ask once for the block itself; it goes to the screen, and nothing more is spoken.
                        if (not shown_nudged and not shown and not has_format(reply_text) and not acted
                                and (st.get("want_format") or (says_shown(reply_text) and not args.chat))):
                            shown_nudged = True
                            emit("FORMAT", f"nudge: said it's shown but wrote no block: {reply_text[:120]!r}")
                            trace("act", "Said it was on screen but wrote nothing: asked for the block itself")
                            messages.append({"role": "assistant", "content": reply_text})
                            messages.append({"role": "user", "content": show_nudge(st.get("want_format"), bool(args.chat))})
                            continue
                        # A clear action request answered with a plan, or with a short line and no tool
                        # ("Pause the music."), gets one nudge to act; questions and refusals don't.
                        echo_ = (not acted and reply_text and len(reply_text.split()) <= 20 and "?" not in reply_text
                                 and not refusal_phrase(reply_text))
                        # A reply that shows something on screen (a table, diagram, chart) is the answer, not a promise.
                        on_screen_ = bool(shown) or "```" in (reply_text or "")
                        if act_req["on"] and not used_tool and not on_screen_ and (guard.get("plan") or announces_plan(reply_text) or echo_):
                            if not plan_nudged:
                                plan_nudged = True
                                emit("TOOLCALL", f"nudge: announced instead of acting: {reply_text[:120]!r}")
                                if env("DEBUG_GEN") == "1":
                                    emit("GEN", f"nudged reply (len {len(reply_text)}, shown {len(shown)}): {reply_text[-300:]!r}")
                                trace("act", "Described the action instead of doing it: asked to act now")
                                messages.append({"role": "assistant", "content": reply_text})
                                messages.append({"role": "user", "content": ACT_NUDGE})
                                continue
                            # Still no tool: offer a one-click retry instead of a promise.
                            event(t="doit", text=text)
                            trace("act", "Still no tool call: showing a 'Do it' button")
                            say("I didn't manage to do that. Tap Do it to try again.")
                            break
                        # A claim is only suspicious if no action tool actually ran in this turn.
                        suspicious = args.tools and not acted and (
                            guard["hit"] or claims_action(reply_text) or (used_tool and announces_action(reply_text)))
                        if suspicious and not nudged:
                            nudged = True
                            emit("TOOLCALL", f"nudge: reply announced an action without a tool call: {reply_text[:120]!r}")
                            if claims_action(reply_text) and not guard["hit"]:
                                # Only when the claim was already spoken; a caught one was never voiced.
                                say("Sorry, I haven't actually done that yet.")
                            messages.append({"role": "assistant", "content": reply_text})
                            messages.append({"role": "user", "content": NUDGE})
                            used_tool = True  # keep the next answer buffered
                            continue
                        if suspicious and nudged and claims_action(reply_text):
                            emit("TOOLCALL", "still no tool call after nudge: said so honestly")
                            say(HONEST)
                            messages.append({"role": "assistant", "content": HONEST})
                            break
                        if not live and reply_text:
                            say(reply_text)
                        if (reply_text and args.tools and choice_fix is None and not internal and not cancelled()
                                and _round < rounds - 1 and asks_choice_in_speech(reply_text)):
                            # v0.14.1: asked the user to pick in words: one quiet pass turns it into an option card.
                            choice_fix = reply_text
                            emit("TOOLCALL", f"choice asked in speech: asking for ask_choice ({reply_text[-120:]!r})")
                            messages.append({"role": "assistant", "content": reply_text})
                            messages.append({"role": "user", "content": CHOICE_NUDGE})
                            continue
                        if reply_text:
                            messages.append({"role": "assistant", "content": reply_text})
                        break
                    used_tool = True
                    call = calls[0]
                    if (re_ := top_n_rewrite(text, call)) is not call:
                        emit("TOOLCALL", f"top-N request: {call['name']} became web_search_and_open {re_['arguments']}")
                        call = re_
                    name, targs = call["name"], dict(call["arguments"])
                    trace("call", plain_call(name, call["arguments"]), tool=name)   # v0.17.1: plain words, not the call
                    messages.append({"role": "assistant", "content": reply_text,
                                     "tool_calls": [{"type": "function",
                                                     "function": {"name": name, "arguments": targs}}]})
                    if name == "ask_choice":
                        opts = []
                        for o in (targs.get("options") or []):
                            o = str(o).strip()
                            if o and o.casefold() not in {x.casefold() for x in opts}:
                                opts.append(o)   # identical options make a useless question
                        opts = opts[:6]
                        if len(opts) >= 2:
                            q = str(targs.get("question") or "").strip()
                            try:   # v0.11: Juno's recommended option (1-based); without one, the first is her pick
                                rec_ = int(targs.get("recommended") or 0) - 1
                            except (TypeError, ValueError):
                                rec_ = -1
                            rec_ = rec_ if 0 <= rec_ < len(opts) else (-1 if targs.get("quiz") else 0)
                            st["pending_choice"] = {"question": q, "options": opts, "quiz": bool(targs.get("quiz")),
                                                    "correct": targs.get("correct"), "explanation": targs.get("explanation"),
                                                    "allow_other": bool(targs.get("allow_other"))}
                            event(t="choice", question=q, options=opts, quiz=bool(targs.get("quiz")),
                                  allow_other=bool(targs.get("allow_other")), recommended=rec_)
                            if choice_fix is None:   # a choice asked in speech was already heard
                                say(spoken_choice(q, opts))
                            emit("TOOLCALL", f"ask_choice {json.dumps(targs)[:200]} awaiting an answer")
                            break
                        if choice_fix is not None:   # the spoken question stays as it was, without a card
                            messages[-1] = {"role": "assistant", "content": choice_fix}
                            break
                        # Not enough options: tell the model, never forward it to the app.
                        messages.append(tool_message({"ok": False, "error": "ask_choice needs a question and 2 to 6 different options."}))
                        continue
                    if name in MULTI_OPEN:
                        targs = merge_calls([{"name": name, "arguments": targs}])[0]["arguments"]
                    n_open = open_targets(name, targs, len(web.last_sources or []))
                    if n_open > web.max_tabs:
                        messages.append(tool_message({"ok": False, "error": f"That's {n_open} pages; the limit is {web.max_tabs} at once "
                                                      "(Settings, Online). Ask the user which ones, or open the first ones."}))
                        continue
                    if name in NEEDS_CONFIRMATION or (name != "read_page" and n_open > confirm_tabs):
                        for key in ("event_id", "reminder_id"):
                            if targs.get(key) in st["labels"]:
                                targs["_label"] = st["labels"][targs[key]]
                        st["pending"] = {"name": name, "args": targs}
                        event(t="confirm", tool=name, text=describe(name, targs).split(" Should I go ahead")[0])
                        say(describe(name, targs))
                        emit("TOOLCALL", f"{name} {json.dumps(call['arguments'])} awaiting confirmation")
                        break
                    hold = ON_HOLD.get(name)
                    if hold and not spoken:
                        say(hold)
                        marks["hold"] = len(spoken)  # the answer proper starts after this
                    marks.setdefault("r1_end", time.monotonic())
                    result = run_tool(name, targs, "not needed (read-only or navigation)")
                    if name in PRIVATE_READS and result.get("ok"):
                        st["private_ran"] = True
                    last_result["r"] = result
                    marks.setdefault("tool_end", time.monotonic())
                    if name in ACTION_TOOLS and result.get("ok"):
                        acted = True
                    messages.append(tool_message(result))
                    if name in WEB_SEARCHY:
                        webstat["calls"] += 1
                        if result.get("ok"):
                            webstat["sources"] = max(webstat["sources"], len(web.last_sources or []))
                    if (web_turn and name in WEB_SEARCHY and result.get("ok") and webstat["synth"] == "talker"
                            and not st.get("want_format")   # the compact thinker answers in speech only, no table
                            and not queued and not args.chat and wants_comparison(text) and brains["thinker"] is not None):
                        # Weighing several options: the thinker, on the compact results only (not the history).
                        said_t = thinker_compact(text, result)
                        if said_t:
                            webstat["synth"] = "thinker"
                            messages.append({"role": "assistant", "content": said_t})
                            break
                        webstat["synth"] = "talker (thinker too slow)"

                said = (" ".join(said_parts) if not args.chat else
                        "".join(p_ if p_.endswith("\n") else p_ + "\n" for p_ in said_parts)).strip()
                if (rp := refusal_phrase(said)):
                    emit("REFUSAL", f"{rp!r} in reply to {text[:120]!r}: {said[:240]!r}")
                interrupted = cancelled() and not st["closed"]
                answered_ = len(spoken) > marks.get("hold", 0) or bool(shown)
                if interrupted and not answered_ and not internal and not text.startswith("("):
                    # Cut off before any answer (only the "checking" line, if that): the next turn answers this too.
                    carry_keep(text)
                    emit("TURN", f"carried forward (cut off before the answer): {text[:120]!r}")
                if said or shown:
                    md = ""
                    for kind_, body_ in shown:
                        md += ("\n\n" + body_) if kind_ in ("table", "links", "markdown") else f"\n\n```{'' if kind_ == 'code' else kind_}\n{body_}\n```"
                    recorder.add_segment((first_audio or time.monotonic()) - recorder.start_mono, "Juno",
                                         said + (" [interrupted]" if interrupted else "") + md)
                    # v0.12: the topic map updates after this reply has been spoken (never during it).
                    if topics_on["on"] and not interrupted and text and not text.startswith("(") \
                            and not topic_small_talk(text):
                        topics_on["pending"] = (topics_on["pending"] + [(text[:400], (said + md)[:1200])])[-3:]
                if web_turn or webstat["calls"]:
                    hosts_ = [(urlparse(s_.get("url", "")).hostname or "").removeprefix("www.") for s_ in (web.last_sources or [])]
                    names_ = {h_.split(".")[0] for h_ in hosts_ if h_} | {"wikipedia", "according to", "based on"}
                    cited_ = any(n_ in said.lower() for n_ in names_ if len(n_) > 2)
                    emit("WEB", f"web_turn={web_turn} searches={webstat['calls']} forced={webstat['forced'] or '-'} "
                                f"sources={webstat['sources']} cited={cited_} answer_by={webstat['synth']} "
                                f"ack={marks['ack'] - t_end if 'ack' in marks else -1:.2f}s "
                                f"first_audio={(first_audio - t_end) if first_audio else -1:.2f}s "
                                f"answer_start={marks['answer_start'] - t_end if 'answer_start' in marks else -1:.2f}s "
                                f"total={time.monotonic() - t_end:.2f}s{' interrupted' if interrupted else ''}: {text[:100]!r}")
                if interrupted and messages and messages[-1]["role"] == "user":
                    messages.append({"role": "assistant", "content": (said + " ...") if said else "..."})
                if first_audio is not None:
                    lat = first_audio - t_end
                    st["latencies"].append(lat)
                    llm_s = max(perf["llm_s"], 1e-6)
                    emit("LATENCY", f"end-of-speech to first audio {lat:.2f}s = wait for pause "
                                    f"{t_stt - t_end:.2f} + stt {stt_ms / 1000:.2f} + llm to first clause "
                                    f"{marks.get('chunk1', first_audio) - marks['stt_done']:.2f} + tts "
                                    f"{first_audio - marks.get('chunk1', first_audio):.2f} (prompt "
                                    f"{perf['new_tokens']} new tokens, {perf['tokens']} tokens, llm "
                                    f"{perf['tokens'] / llm_s:.1f} tok/s, tts {perf['tts_s']:.1f}s for "
                                    f"{perf['audio_s']:.1f}s audio, total {time.monotonic() - t_llm:.1f}s"
                                    f"{', thought %.1fs' % marks['think_s'] if 'think_s' in marks else ''}"
                                    f"{', answer after tools at %.2fs' % (marks['answer_start'] - t_end) if 'answer_start' in marks else ''}"
                                    f"{' [tool call decided %.2fs, tool done %.2fs, first answer token %.2fs after %d new prompt tokens]' % (marks['r1_end'] - t_end, marks['tool_end'] - t_end, marks['r2_tok1'] - t_end, marks['r2_prompt']) if 'r2_tok1' in marks else ''}"
                                    f", net={'online' if net.online else 'offline'})"
                                    f"{' interrupted' if interrupted else ''}")
                    if perf.get("rows"):
                        emit("SPEECH", " | ".join(
                            f"{r_['c']}c dec {r_['dec']:.2f} ahead {r_['ahead']:.2f} first {r_.get('first', -1):.2f} "
                            f"gap {r_.get('gap', 0):.2f} tts {r_.get('tts', 0):.2f}/{r_.get('sp', 0):.2f}s" for r_ in perf["rows"]))
                    # v0.9.2: one line per turn with each stage of the voice path (tools/voice_pipeline_test.py
                    # measures the same things offline).
                    r_ = st.get("route") or {}
                    emit("TIMING", f"route={r_.get('route', 'talker')}/{r_.get('kind', '-')} route_ms={r_.get('ms', 0):.0f} "
                                   f"first_audio_after_speech={lat:.2f}s stt={stt_ms / 1000:.2f}s talker_first_token="
                                   f"{marks['tok1'] - t_llm if 'tok1' in marks else -1:.2f}s first_clause="
                                   f"{marks.get('chunk1', first_audio) - t_llm:.2f}s tts_first_audio="
                                   f"{perf['tts_first'] if perf['tts_first'] is not None else -1:.2f}s "
                                   f"first_audio_after_talker_start={first_audio - t_llm:.2f}s speech_rtf="
                                   f"{perf['tts_s'] / max(perf['speech_s'], 1e-6):.2f} speech={perf['speech_s']:.1f}s "
                                   f"gaps={perf['gap_s']:.2f}s/{perf['gaps']} voice={voice} spoke={perf.get('spoke', '-')}{packs.fallback_note()} "
                                   f"wired={wired_box['gb']:.1f}GB swap_used={swap_used_gb():.1f}GB")
            finally:
                if gen_id == st["gen"]:
                    st["busy"] = False
                    if not st["closed"]:
                        set_state("listening")
                        thinker_catch_up()   # first in the idle queue: a turn waiting for the thinker matters more than the map
                        if topics_on["pending"]:
                            topic_later()
                        if BRIEF_MODE and not cloud_brief_ok():
                            local_brief_later(brief_st["turn"])   # ahead of the map: both only run while nobody speaks
                        if not args.chat:
                            keep_resident(quiet=True)   # v0.19.1: the talker's caches grew this turn

        # ---------------- websocket plumbing ----------------
        async def sender():
            while True:
                msg = await out_q.get()
                if msg is None or ws.closed:
                    return
                try:
                    await ws.send_bytes(msg)
                except (aiohttp.ClientConnectionResetError, ConnectionResetError):
                    return

        async def autosave():
            while not st["closed"]:
                await asyncio.sleep(10)
                if recorder.has_text() and not recorder.finished:
                    try:
                        recorder.save(final=False)
                    except OSError as exc:
                        emit("ERROR", f"autosave failed: {exc}")

        lang = {"code": persona_language(persona)}

        def use_voice(v_: str) -> str:
            """Load a voice pack if needed; Ming Emma instead when it can't load or memory is tight. Returns the
            voice actually in use (and tells the app when it fell back)."""
            nonlocal voice
            p_ = pack_of(v_)
            reason = ""
            if p_ and p_ not in packs.models:
                need = PACK_GB.get(p_, 1.0)
                # One voice pack at a time: the one loaded now is dropped first, so its memory counts as free.
                free = available_gb() + sum(PACK_GB.get(o_, 0.0) for o_ in packs.models if o_ != p_)
                if need and free < need + 1.0:
                    reason = f"only {free:.1f} GB free"
                else:
                    try:
                        packs.ensure(v_)     # load the chosen voice pack before the first reply
                        keep_resident()
                    except Exception as exc:
                        reason = f"it didn't load ({str(exc)[:80]})"
            if reason and v_ != FALLBACK_VOICE:
                emit("ERROR", f"voice {v_}: {reason}; using {FALLBACK_VOICE}")
                event(t="voice_fallback", voice=v_, reason=reason)
                v_ = FALLBACK_VOICE
                try:
                    packs.ensure(v_)
                except Exception as exc:
                    emit("ERROR", f"fallback voice {v_} didn't load either: {exc}")
            voice = v_
            return v_

        def prime_session():
            if pack_of(voice):
                use_voice(voice)
            if lang["code"] != "en":
                use_stt(MULTILINGUAL_STT)
            prime(messages)
            st["cache_tokens"] = shared["tokens"]
            if brains["thinker"] is not None:
                prime_brain_later(brains["thinker"], messages)   # in the background; talker turns go first

        gpu_jobs.put(prime_session)
        emit("STATUS", f"session start mode=Juno voice={voice} think={think} personality={personality or 'Custom'}")
        trace("personality", f"Personality: {personality or 'Custom'}")
        await ws.send_bytes(b"\x00")
        event(t="note", path=str(recorder.path), resumed=recorder.prior is not None)
        event(t="day", **day_box.snapshot())   # habits and today's filed items for the Day panel
        event(**topics.event()) if not topics.empty() else event(t="topicmap", reset=True)
        set_state("listening")
        send_task = asyncio.create_task(sender())
        save_task = asyncio.create_task(autosave())
        carry = np.zeros(0, np.float32)
        try:
            async for msg in ws:
                if msg.type == aiohttp.WSMsgType.BINARY and msg.data and msg.data[0] == 1:
                    pcm = np.frombuffer(msg.data[1:], dtype="<i2").astype(np.float32) / 32768.0
                    mic_q.put(pcm)
                elif msg.type == aiohttp.WSMsgType.TEXT:
                    try:
                        data = json.loads(msg.data)
                    except ValueError:
                        continue
                    if data.get("type") == "end_turn":
                        mic_q.put("END")
                    elif data.get("type") == "stop_speaking":
                        barge_in()
                    elif data.get("type") == "topic_style":
                        # v0.12: a style picked by hand pins it for this talk; "auto" lets Juno pick again.
                        topics.set_style(str(data.get("style") or ""))
                        if not topics.empty():
                            event(**topics.event())
                    elif data.get("type") == "topics":
                        topics_on["on"] = bool(data.get("on"))
                        if topics_on["on"] and topics_on["pending"] and not st["busy"]:
                            gpu_jobs.put(topic_later)
                    elif data.get("type") == "analyst":
                        # v0.18: Settings > Brain turned the cloud notes on or off; it applies from the next turn.
                        analyst_live["on"] = bool(data.get("on")) and analyst_ref is not None and BRIEF_MODE
                        if not analyst_live["on"] and cloud_analyst is not None:
                            cloud_analyst.cancel()
                        emit("BRIEF", f"cloud notes {'on' if analyst_live['on'] else 'off'} (from Settings)")
                        event(t="analyst", on=analyst_live["on"])
                    elif data.get("type") == "route":
                        # v0.15: the Model panel pinned a brain (or Auto). It applies from the next turn: this turn's
                        # route was already read. A pinned thinker that is asleep starts waking now, in the background.
                        r_new = str(data.get("route") or "auto")
                        if r_new not in ("auto", "talker", "thinker", "heavy"):
                            r_new = "auto"
                        if r_new == "thinker" and not thinker_on():
                            r_new = "auto"
                        if r_new == "heavy" and heavy_cloud is None:
                            r_new = "auto"
                        if r_new != route_pin["v"]:
                            route_pin["v"] = r_new
                            emit("ROUTE", f"pinned in the Model panel: {r_new} (from the next turn)")
                            trace("route", "Auto: the router picks each turn" if r_new == "auto" else f"Pinned: the {r_new} answers from your next turn")
                            if r_new == "thinker" and brains["thinker"] is None:
                                wake_thinker(messages)
                        event(t="route", route=route_pin["v"], requested=str(data.get("route") or ""))
                    elif data.get("type") == "voice":
                        # v0.10.1: Settings > Voice (or the menu bar) picked a voice mid-conversation. It applies
                        # from the next sentence; when Juno is quiet, it loads now so the next reply doesn't wait.
                        v_new = str(data.get("voice") or "")
                        if not voice_ok(v_new):
                            emit("ERROR", f"unknown voice {v_new!r}; staying with {voice}")
                            event(t="voice", voice=voice, ok=False, requested=v_new)
                        elif v_new != voice or st.get("want_voice"):
                            st["want_voice"] = v_new

                            def switch_voice(v_new=v_new):
                                w_ = st.pop("want_voice", None)
                                got = use_voice(w_) if w_ else voice
                                emit("STATUS", f"voice now {got}")
                                event(t="voice", voice=got, ok=got == v_new, requested=v_new)

                            gpu_jobs.put(switch_voice)
                            trace("voice", f"Voice: {v_new}")
                        else:
                            event(t="voice", voice=voice, ok=True, requested=v_new)
                    elif data.get("type") == "noise":
                        # Settings > Voice: background noise handling and interrupt sensitivity, live.
                        try:
                            sens_ = float(data.get("sensitivity", detector["d"].sensitivity))
                        except (TypeError, ValueError):
                            sens_ = detector["d"].sensitivity
                        detector["d"] = make_detector(str(data.get("mode") or detector["d"].mode), sens_)
                        trace("noise", f"Background noise handling: {detector['d'].mode}, sensitivity {sens_:.2f}")
                    elif data.get("type") == "pause":
                        # The page suspended (or resumed) its audio: nothing plays or is heard meanwhile.
                        now_ = time.monotonic()
                        if data.get("on"):
                            st["paused_at"] = st.get("paused_at") or now_
                            trace("pause", "Paused")
                        elif st.get("paused_at"):
                            held = now_ - st["paused_at"]
                            if st["play_until"] > st["paused_at"]:
                                st["play_until"] += held
                            st["paused_at"] = 0.0
                            trace("pause", f"Resumed after {held:.0f} s")
                    elif data.get("type") == "persona":
                        if data.get("temp") is not None:
                            try:
                                st["temp"] = min(1.2, max(0.0, float(data["temp"])))
                            except (TypeError, ValueError):
                                pass
                        new = str(data.get("text") or "").strip()
                        name_ = str(data.get("name") or "").strip()[:40] or "Custom"
                        built = build_messages(new)[0] if new else None
                        if built and built["content"] != messages[0]["content"]:
                            # Next reply uses it: the system prompt changes, so the KV cache re-primes once.
                            messages[0] = built
                            recorder.personality = name_
                            lang["code"] = persona_language(new)
                            gpu_jobs.put(lambda: use_stt(MULTILINGUAL_STT if lang["code"] != "en" else args.stt))

                            def reprime():
                                # Re-prime now, in the background, so the next reply doesn't pay for it.
                                if st["busy"]:
                                    return
                                prime(messages)
                                st["cache_tokens"] = shared["tokens"]
                                if brains["thinker"] is not None:
                                    prime_brain_later(brains["thinker"], messages)
                            gpu_jobs.put(reprime)
                            st["announce"] = name_
                            emit("STATUS", f"personality switched to {name_}")
                            trace("personality", f"Personality: {name_}")
                            event(t="personality", name=name_)
                    elif data.get("type") == "screen_context":
                        if not data.get("active"):
                            st["screen"] = None
                            st["watch_for"] = ""
                            trace("screen", "Stopped watching the screen")
                        else:
                            prev = st.get("screen") or {}
                            st["screen"] = {k: str(data.get(k) or "")[:1500] for k in ("app", "window", "text")}
                            st["screen"]["excluded"] = bool(data.get("excluded"))
                            key = (st["screen"]["app"], st["screen"]["window"])
                            if not st["screen"]["excluded"] and key not in recorder.watched:
                                recorder.watched.append(key)
                            if (prev.get("app"), prev.get("window")) != key:
                                trace("screen", f"Watching: {key[0]} - {key[1]}" if not st["screen"]["excluded"] else f"{key[0]} is excluded: not read")
                            cond = st.get("watch_for")
                            if cond and st["screen"]["text"] and not st["busy"] and not st["screen"]["excluded"]:
                                snap = dict(st["screen"])

                                def check(c=cond, sc=snap):
                                    ans = side_llm([{"role": "user", "content": (
                                        f"Screen text (OCR) from {sc['app']} - {sc['window']}:\n{sc['text'][:1200]}\n\n"
                                        f"Does this show that: {c}? Answer only yes or no.")}], 3).strip().lower()
                                    if ans.startswith("yes") and st.get("watch_for") == c and not st["busy"]:
                                        st["watch_for"] = ""
                                        g_ = st["gen"] + 1
                                        st["gen"] = g_
                                        st["busy"] = True
                                        reply(None, time.monotonic(), g_,
                                              typed=f"(Screen watch: '{c}' now looks true on screen. Tell the user in one short sentence.)")
                                gpu_jobs.put(check)
                    elif data.get("type") == "show_thinking":
                        show["on"] = bool(data.get("on"))
                    elif data.get("type") == "mic_muted":
                        if data.get("on"):
                            mic_q.put("MUTE")
                    elif data.get("type") == "voice_muted":
                        st["mute_voice"] = bool(data.get("on"))
                        if st["mute_voice"]:
                            st["play_until"] = 0.0
                            send(6)  # stop what's playing now
                    elif data.get("type") == "undo_file":
                        # Undo the last automatic filing (reminders and events made a moment ago).
                        def undo_job(items_=list(st.pop("undo", []) or [])):
                            for u_ in items_:
                                call_app_tool("delete_reminder" if u_["tool"] == "reminder" else "delete_event",
                                              {"reminder_id" if u_["tool"] == "reminder" else "event_id": u_["id"]}, timeout=10)
                                day_box.remove_filed(u_["text"])
                            event(t="undone", count=len(items_))
                            event(t="day", **day_box.snapshot())
                        gpu_jobs.put(undo_job)
                    elif data.get("type") == "day_finalise":
                        gpu_jobs.put(lambda: (day_box.finalise(side_llm), event(t="day", **day_box.snapshot())))
                    elif data.get("type") == "file_answer" and st.get("pending_file"):
                        # The filing card: OK (with any edits the owner made) or Cancel.
                        st["file_edit"] = data.get("items") if isinstance(data.get("items"), list) else None
                        typed = "Yes." if data.get("answer") == "yes" else "No."
                        gen_id = st["gen"] + 1
                        st["gen"] = gen_id
                        st["busy"] = True
                        set_state("thinking")
                        gpu_jobs.put(lambda t_=typed, g_=gen_id, e_=time.monotonic(): reply(None, e_, g_, typed=t_))
                    elif data.get("type") == "choice" and st.get("pending_choice"):
                        # A clicked or keyed option: answer it like a spoken turn.
                        try:
                            i_ = int(data.get("index"))
                        except (TypeError, ValueError):
                            i_ = -1
                        if 0 <= i_ < len(st["pending_choice"].get("options") or []):
                            st["pending_choice"]["clicked"] = i_
                        else:
                            # v0.11: an answer in the owner's own words (the box under the options) is an answer,
                            # not a new request (index -1 used to pick the last option).
                            st["pending_choice"]["allow_other"] = True
                        typed = str(data.get("text") or "")[:200] or "(chose an option)"
                        if assistant_audible():
                            barge_in()
                        gen_id = st["gen"] + 1
                        st["gen"] = gen_id
                        st["busy"] = True
                        set_state("thinking")
                        gpu_jobs.put(lambda t_=typed, g_=gen_id, e_=time.monotonic(): reply(None, e_, g_, typed=t_))
                    elif data.get("type") == "say" and data.get("image"):
                        img = str(data.get("image"))
                        if os.path.isfile(img):
                            typed = str(data.get("text", ""))[:2000]
                            gen_id = st["gen"] + 1
                            st["gen"] = gen_id
                            st["busy"] = True
                            set_state("thinking")
                            gpu_jobs.put(lambda t_=typed, g_=gen_id, i_=img, e_=time.monotonic(): reply(None, e_, g_, typed=t_, image=i_))
                    elif data.get("type") in ("confirm", "say"):
                        # A tapped Confirm/Cancel or a typed turn: handled like a spoken one, minus STT.
                        typed = {"yes": "Yes.", "no": "No."}.get(data.get("answer"), "") if data["type"] == "confirm" \
                            else str(data.get("text", ""))[:2000]
                        if typed.strip():
                            if assistant_audible():
                                barge_in()
                            gen_id = st["gen"] + 1
                            st["gen"] = gen_id
                            st["busy"] = True
                            set_state("thinking")
                            gpu_jobs.put(lambda t_=typed, g_=gen_id, e_=time.monotonic(): reply(None, e_, g_, typed=t_))
                elif msg.type in (aiohttp.WSMsgType.ERROR, aiohttp.WSMsgType.CLOSE):
                    break
        finally:
            st["closed"] = True
            st["gen"] += 1
            out_q.put_nowait(None)
            save_task.cancel()
            # wait for any in-flight reply to notice the cancel
            done = threading.Event()
            gpu_jobs.put(done.set)
            await asyncio.to_thread(done.wait, 10)
            def drop_topics() -> None:   # GPU thread: the map's own cache (~0.1 GB) leaves with the talk
                idle_jobs[:] = [j_ for j_ in idle_jobs if not (isinstance(j_[0], tuple) and j_[0][:2] == ("topics", id(topics)))]
                topic_job.cache = None
            gpu_jobs.put(drop_topics)
            path = recorder.finish()
            if path is not None:
                emit("SESSION_SAVED", str(path))
                user_words = sum(len(t.split()) for _, sp, t in recorder.segments if sp == "You")
                if user_words >= 8:
                    gpu_jobs.put(lambda p=path: remember(p))
            while deferred_notes:   # summaries put off while this conversation ran
                gpu_jobs.put(lambda p=deferred_notes.pop(0): remember(p))
            while deferred_recaps:  # v0.13: recaps put off while this conversation ran
                gpu_jobs.put(lambda p=deferred_recaps.pop(0): recap(p))
            while deferred_extras:  # v0.17: map extras put off while this conversation ran
                gpu_jobs.put(lambda p=deferred_extras.pop(0): map_extra(p))
            if speech["id"] != args.stt:
                gpu_jobs.put(lambda: use_stt(args.stt))
            lats = st["latencies"]
            if lats:
                emit("STATUS", f"session end: {len(lats)} replies, latency median "
                               f"{sorted(lats)[len(lats) // 2]:.2f}s, max {max(lats):.2f}s, "
                               f"peak {mx.get_peak_memory() / 1e9:.2f}GB")
            else:
                emit("STATUS", "session end")
            await send_task

    deferred_notes: list[Path] = []

    def remember(note: Path) -> None:
        """After a session: summary into the note, new facts into Profile.md, then re-prime."""
        t0 = time.time()
        try:
            prompt = build_summary_prompt(vault, transcript_of(note))
            chat = tokenizer.apply_chat_template([{"role": "user", "content": prompt}],
                                                 add_generation_prompt=True, tokenize=False,
                                                 enable_thinking=False)
            parts = []
            for r in stream_generate(lm, tokenizer, chat, max_tokens=800, sampler=make_sampler(temp=0.2)):
                if lock.locked():
                    # A new conversation started: it goes first; this summary runs after it ends.
                    deferred_notes.append(note)
                    emit("MEMORY", f"summary deferred after {time.time() - t0:.1f}s: a new conversation started")
                    return
                parts.append(r.text)
            out = "".join(parts)
            data = parse_json_object(out)
            summary = str(data.get("summary", "")).strip()
            if summary:
                add_summary_to_note(note, summary)
            try:
                day_box.add_conversation(note, summary)
            except Exception as exc_:
                emit("ERROR", f"journal: {exc_}")
            if str(data.get("review", "")).strip():
                add_review_to_note(note, str(data["review"]))
            n = merge_profile(vault, data, data.get("resolved_threads") or [])
            write_index(vault)
            memory.reload()
            emit("MEMORY", f"saved summary and {n} profile updates in {time.time() - t0:.1f}s")
            emit("SESSION_SAVED", str(note))
            if not recap(note, summary):
                return   # a new conversation started: the recap runs after it
        except Exception as exc:
            emit("ERROR", f"memory update failed: {exc!r}")
        try:
            t1 = time.time()
            prime(build_messages(last_persona["text"]), disk=not lock.locked())  # ready for the next session
            emit("STATUS", f"re-primed for next session in {time.time() - t1:.1f}s")
        except Exception as exc:
            emit("ERROR", f"re-prime failed: {exc!r}")

    def recap(note: Path, summary: str = "") -> bool:
        """v0.13: the Recap section (History option B): one call after the summary call, never during a talk.
        Returns False when a new conversation started and the recap was put off until it ends."""
        t0 = time.time()
        try:
            text_ = note.read_text(encoding="utf-8")
            if not summary:
                m_ = re.search(r'^summary: (".*")$', text_, re.M)
                summary = json.loads(m_.group(1)) if m_ else ""
            prompt = build_recap_prompt(text_, summary)
            if not prompt:
                return True
            chat = tokenizer.apply_chat_template([{"role": "user", "content": prompt}],
                                                 add_generation_prompt=True, tokenize=False,
                                                 enable_thinking=False)
            parts, n_tok = [], 0
            for r in stream_generate(lm, tokenizer, chat, max_tokens=1000, sampler=make_sampler(temp=0.2)):
                if lock.locked():
                    deferred_recaps.append(note)
                    emit("MEMORY", f"recap deferred after {time.time() - t0:.1f}s: a new conversation started")
                    return False
                parts.append(r.text)
                n_tok += 1
            k_ = write_recap(note, "".join(parts))
            if k_ < 0:
                emit("MEMORY", f"recap skipped (nothing to review) after {time.time() - t0:.1f}s")
            else:
                emit("MEMORY", f"recap written in {time.time() - t0:.1f}s ({n_tok} tokens, {k_} key moments linked)")
                emit("SESSION_SAVED", str(note))
        except Exception as exc:
            emit("ERROR", f"recap failed: {exc!r}")
        if not map_extra(note):
            return False
        # v0.17: a quiet moment after a talk also fills in one older note that has a map but no extras yet.
        for old_ in map_backlog(vault / "Sessions", limit=1):
            if old_ != note and not lock.locked():
                map_extra(old_)
        return True

    def map_extra(note: Path) -> bool:
        """v0.17 Conversation map extras (Why/How ladder, suggested next questions, History subjects): one call
        after the Recap, never during a talk. Returns False when a new talk started (it runs after that one)."""
        t0 = time.time()
        try:
            text_ = note.read_text(encoding="utf-8")
            prompt = build_map_prompt(text_, vault, map_subjects(vault / "Sessions"))
            if not prompt:
                return True
            chat = tokenizer.apply_chat_template([{"role": "user", "content": prompt}],
                                                 add_generation_prompt=True, tokenize=False,
                                                 enable_thinking=False)
            parts, n_tok, cap = [], 0, 1600   # v0.19: 700 most likely cut the 0.18.0 'Sunday hike' reply off mid-JSON (23.8 s, about 700 tokens)
            for r in stream_generate(lm, tokenizer, chat, max_tokens=cap, sampler=make_sampler(temp=0.2)):
                if lock.locked():
                    deferred_extras.append(note)
                    emit("MEMORY", f"map extras deferred after {time.time() - t0:.1f}s: a new conversation started")
                    return False
                parts.append(r.text)
                n_tok += 1
            raw = "".join(parts)
            # v0.19: the raw reply goes to server.log (one JSON-quoted line), so a skip can be told from a parse failure.
            emit("MAPRAW", f"{note.name} {n_tok} tokens{' (hit the cap)' if n_tok >= cap else ''}: {json.dumps(raw)}")
            kind_ = write_map_extra(note, raw)
            said_ = {"ok": "written", "cut": "written from a cut-off reply", "skip": "skipped (the model: small talk)",
                     "parse": "not readable (will try again later)"}.get(kind_, kind_)
            emit("MEMORY", f"map extras {said_} in {time.time() - t0:.1f}s, {n_tok} tokens ({note.name})")
            if kind_ in ("ok", "cut"):
                emit("SESSION_SAVED", str(note))
        except Exception as exc:
            emit("ERROR", f"map extras failed: {exc!r}")
        return True

    deferred_recaps: list[Path] = []
    deferred_extras: list[Path] = []

    async def handle_root(_):
        resp = web.FileResponse(ui_dir / "index.html")
        resp.headers["Cache-Control"] = "no-store"
        return resp

    previews: dict[str, bytes] = {}

    async def handle_preview(request):
        """A short sample of a voice as WAV, for the picker's play buttons."""
        import io
        import wave as wavemod

        v = request.query.get("voice", "")
        if not voice_ok(v):
            return web.Response(status=404)
        if v not in previews:
            # v0.10.1: a short sample made by the same engine and speaker, shipped with the app, so a preview
            # never swaps voice models (one at a time) and works mid-conversation.
            from voice_packs import VOICE_DIRS
            for d_ in VOICE_DIRS:
                f_ = d_ / f"preview-{v.replace(':', '-')}.wav"
                if f_.exists():
                    previews[v] = f_.read_bytes()
                    break
        if v not in previews and pack_of(v) not in packs.models and lock.locked():
            # Making it live would unload the conversation's voice for a few seconds: not mid-conversation.
            return web.Response(status=409, text="Preview this voice when the conversation is over.")
        if v not in previews:
            loop = asyncio.get_running_loop()
            fut = loop.create_future()

            def job():
                try:
                    pcm = np.concatenate(list(tts_pcm(PREVIEW_TEXT, v)))
                    loop.call_soon_threadsafe(fut.set_result, pcm)
                except Exception as exc:  # pragma: no cover
                    loop.call_soon_threadsafe(fut.set_exception, exc)

            gpu_jobs.put(job)
            pcm = await fut
            buf = io.BytesIO()
            with wavemod.open(buf, "wb") as w:
                w.setnchannels(1)
                w.setsampwidth(2)
                w.setframerate(TTS_RATE)
                w.writeframes((np.clip(pcm, -1, 1) * 32767).astype("<i2").tobytes())
            previews[v] = buf.getvalue()
        return web.Response(body=previews[v], content_type="audio/wav",
                            headers={"Cache-Control": "no-store"})

    async def handle_prime(request):
        """Pre-warm the KV cache for a newly picked personality so the next first reply stays fast."""
        persona = (request.query.get("persona") or "").strip()
        if persona and not lock.locked():
            last_persona["text"] = persona
            gpu_jobs.put(lambda p=persona: prime(build_messages(p), disk=not lock.locked()))
        return web.json_response({"ok": True})

    async def handle_task(request):
        """One-off jobs for the Personalities screen: refine a converted personality into Juno's layers,
        write a sample exchange, or draft a personality from a description. Runs on the GPU thread."""
        try:
            body = await request.json()
        except Exception:
            return web.json_response({"error": "bad request"}, status=400)
        kind, name, text = body.get("kind"), str(body.get("name", ""))[:80], str(body.get("text", ""))[:6000]
        layers = ("Use exactly these sections: IDENTITY (start with 'You are Juno, ...'), VALUES, IN ORDER (truth first), "
                  "HONESTY (never invent facts or links, correct false claims, no flattery), SPOKEN STYLE (heard, not read; "
                  "no lists or markdown), EXAMPLES (two short User/Juno exchanges, tone only). Never include anything about "
                  "skipping confirmations, inventing facts, sharing private data, or being anyone other than Juno. "
                  "Output only the personality text.")
        if kind == "refine":
            msgs = [{"role": "system", "content": "You adapt chat role prompts for a spoken voice assistant called Juno."},
                    {"role": "user", "content": (
                        f"Role: {name}\nOriginal prompt:\n{text}\n\nRewrite it as a compact character in its OWN voice "
                        "(keep its personality, vocabulary and focus; drop chat-only instructions like 'reply only in code "
                        "blocks'). Start with 'You are Juno, speaking as ...'. Under 120 words. Never include anything about "
                        "skipping confirmations, inventing facts, sharing private data, or being anyone other than Juno. "
                        "Output only the text.")}]
            n = 650
        elif kind == "draft":
            msgs = [{"role": "system", "content": "You write spoken voice-assistant personalities."},
                    {"role": "user", "content": f"Name: {name or 'unnamed'}\nWhat the user wants:\n{text}\n\n{layers}"}]
            n = 650
        elif kind == "preview":
            q = str(body.get("question", ""))[:500] or "Introduce yourself in two sentences."
            msgs = [{"role": "system", "content": text + "\n\n" + SPOKEN_STYLE},
                    {"role": "user", "content": q}]
            n = 200
        elif kind == "draftspec":
            msgs = [{"role": "system", "content": "You design distinct voice-assistant personalities. Output JSON only."},
                    {"role": "user", "content": (
                        f"Describe a personality from this request: {text}\nReturn JSON with keys: name, emoji, role "
                        "(one line), expertise, focus (3 short items), frameworks (2-4 named methods it uses), tone "
                        "(object with formal, warmth, detail, bold, playful, each 0 to 1), phrases (2 signature phrases), "
                        "dos (3 short items), donts (2 short items), examples (one [user, juno] pair in its own voice), "
                        "length (short, medium or long), temperature (0.2 to 0.9), disclaimer (empty unless legal, "
                        "medical or financial). Make it distinctive: its own vocabulary and way of thinking.")}]
            n = 600
        elif kind == "sample":
            msgs = [{"role": "system", "content": text},
                    {"role": "user", "content": "Write a short sample exchange showing how you talk: two turns, each "
                                                "'User: ...' then 'Juno: ...'. Plain text, no facts about the real user."}]
            n = 220
        else:
            return web.json_response({"error": "unknown kind"}, status=400)
        loop_ = asyncio.get_running_loop()
        fut = loop_.create_future()

        def job():
            try:
                out = side_llm(msgs, n).strip()
            except Exception as exc:
                out = ""
                emit("TASK", f"{kind} failed: {exc}")
            loop_.call_soon_threadsafe(fut.set_result, out)

        gpu_jobs.put(job)
        out = await fut
        emit("TASK", f"{kind} for {name!r}: {len(out)} chars")
        return web.json_response({"text": out})

    async def handle_speak(request):
        """Read aloud (Chat): synthesise text with the chosen voice, returned as WAV."""
        text = (request.query.get("text") or "")[:4000]
        voice_ = request.query.get("voice") or args.voice
        if not voice_ok(voice_):
            voice_ = args.voice
        if not text.strip():
            return web.Response(status=400)
        loop_ = asyncio.get_running_loop()
        fut = loop_.create_future()

        def job():
            import io
            import wave as wavemod
            try:
                said = clean_for_speech(text)
                parts = list(paced(tts_pcm(said, voice_, speed_box["v"]), said))
                pcm = (np.clip(np.concatenate(parts) if parts else np.zeros(1), -1, 1) * 32767).astype("<i2")
                buf = io.BytesIO()
                with wavemod.open(buf, "wb") as w:
                    w.setnchannels(1); w.setsampwidth(2); w.setframerate(TTS_RATE); w.writeframes(pcm.tobytes())
                out = buf.getvalue()
            except Exception as exc:
                emit("ERROR", f"read aloud failed: {exc}")
                out = b""
            loop_.call_soon_threadsafe(fut.set_result, out)

        gpu_jobs.put(job)
        data = await fut
        return web.Response(body=data, content_type="audio/wav") if data else web.Response(status=500)

    async def handle_status(_):
        return web.json_response({"ready": True, "busy": lock.locked(), "mode": "juno", "can_think": can_think,
                                  "online": net.online,
                                  "voices": VOICES})

    app = web.Application()
    app.router.add_get("/", handle_root)
    app.router.add_get("/api/chat", handle_chat)
    app.router.add_get("/api/status", handle_status)
    app.router.add_post("/api/prime", handle_prime)
    app.router.add_post("/api/task", handle_task)
    app.router.add_get("/api/preview", handle_preview)
    app.router.add_get("/api/speak", handle_speak)
    app.router.add_static("/static/", path=str(ui_dir), name="static")

    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind(("127.0.0.1", args.port))
    port = sock.getsockname()[1]

    async def run():
        runner = web.AppRunner(app, handle_signals=False)
        await runner.setup()
        await web.SockSite(runner, sock).start()
        emit("READY", str(port))
        await asyncio.Event().wait()

    asyncio.run(run())


if __name__ == "__main__":
    main()
