"""Text and timing for natural speech: what the voice says, and how long it pauses between chunks.

The speech engines read text literally, and Kokoro's phonemiser mishandles common written forms:
"10:30" became "ten ? thirty", ISO dates and phone numbers were read as large quantities, and "°C",
"e.g.", "Dec" or arrows were dropped or spelled out. `speakable` rewrites those into words the voice
says the way a person would. `pause_after` and `trim_silence` replace the engines' fixed padding
(about 0.75 s around every chunk, even mid-sentence) with pauses that follow the punctuation.

Pure Python, no model imports: tools/test_speech_text.py runs it without a GPU.
"""
from __future__ import annotations

import datetime as _dt
import re

import numpy as np

MONTHS = ["January", "February", "March", "April", "May", "June", "July", "August", "September",
          "October", "November", "December"]
_MON_ABBR = {m[:3].lower(): m for m in MONTHS} | {"sept": "September"}
_ORD = {1: "st", 2: "nd", 3: "rd", 21: "st", 22: "nd", 23: "rd", 31: "st"}

_UNITS = {
    "°C": " degrees", "°F": " degrees Fahrenheit", "°": " degrees",
    "km/h": " kilometres an hour", "kph": " kilometres an hour", "mph": " miles an hour",
    "km": " kilometres", "kg": " kilograms", "mm": " millimetres", "cm": " centimetres",
    "GB": " gigabytes", "MB": " megabytes", "TB": " terabytes", "KB": " kilobytes",
    "ms": " milliseconds", "hrs": " hours", "hr": " hours", "mins": " minutes", "min": " minutes",
    "sec": " seconds", "secs": " seconds",
}
_ABBR = [
    (r"\be\.g\.,?", "for example,"), (r"\bi\.e\.,?", "that is,"), (r"\betc\.", "et cetera."),
    (r"\bvs\.?(?=\s)", "versus"), (r"\bapprox\.", "approximately"), (r"\bw/o\b", "without"),
    (r"\bw/(?=\s)", "with"), (r"\bmins?\.(?=\s)", "minutes"), (r"\bno\.\s?(?=\d)", "number "),
]


def _ordinal(n: int) -> str:
    return f"{n}{_ORD.get(n, 'th')}"


def _date_words(y: int, m: int, d: int, today: _dt.date) -> str:
    try:
        when = _dt.date(y, m, d)
    except ValueError:
        return f"{y} {m} {d}"
    # Australian order, as Juno's owner says it; the year only when it isn't this year.
    s = f"{_ordinal(d)} of {MONTHS[m - 1]}"
    return s if when.year == today.year else f"{s} {y}"


def _time_words(h: int, mi: int, ampm: str = "") -> str:
    suffix = f" {ampm.upper()}" if ampm else ""
    if mi == 0:
        return f"{h} o'clock{suffix}" if not ampm else f"{h}{suffix}"
    if mi < 10:
        return f"{h} oh {mi}{suffix}"
    return f"{h} {mi}{suffix}"


def _phone_words(raw: str) -> str:
    """Digit by digit, grouped as written: "0412 345 678" -> "0 4 1 2, 3 4 5, 6 7 8"."""
    lead = "plus " if raw.strip().startswith("+") else ""
    groups = [g for g in re.split(r"[\s().-]+", raw.replace("+", "")) if g]
    return lead + ", ".join(" ".join(g) for g in groups)


def _url_words(m: re.Match) -> str:
    raw = m.group(0)
    trail = re.search(r"[.,;:!?)\]]*$", raw).group(0)   # sentence punctuation after a link stays
    host = re.sub(r"^(https?://)?(www\.)?", "", raw[: len(raw) - len(trail)]).split("/")[0].split("?")[0]
    return host.replace(".", " dot ") + trail


def speakable(text: str, today: _dt.date | None = None) -> str:
    """Rewrite written forms the voice would misread. Keeps the meaning; never adds content."""
    today = today or _dt.date.today()
    s = text

    s = re.sub(r"(?<!\w)[:;=8][-']?[)(DPp/\\|](?!\w)", "", s)   # emoticons such as :) ;( :D

    # Links and email addresses: say where, not the whole address.
    s = re.sub(r"\b([\w.+-]+)@([\w-]+(?:\.[\w-]+)+)\b",
               lambda m: f"{m.group(1)} at {m.group(2).replace('.', ' dot ')}", s)
    s = re.sub(r"\bhttps?://\S+|\bwww\.\S+", _url_words, s)
    s = re.sub(r"\b[\w-]+\.(?:com|org|net|io|ai|dev|app|co|gov|edu|au|uk)(?:\.[a-z]{2})?(?:/\S*)?",
               _url_words, s)

    # Dates before anything touches their hyphens or slashes.
    s = re.sub(r"\b(\d{4})-(\d{2})-(\d{2})\b",
               lambda m: _date_words(int(m.group(1)), int(m.group(2)), int(m.group(3)), today), s)
    s = re.sub(r"\b(\d{1,2})/(\d{1,2})/(\d{4})\b",   # day/month/year, as written in Australia
               lambda m: _date_words(int(m.group(3)), int(m.group(2)), int(m.group(1)), today), s)
    mon = r"(Jan|Feb|Mar|Apr|Jun|Jul|Aug|Sept?|Oct|Nov|Dec)\.?"
    s = re.sub(rf"\b{mon}(?=\s+\d)", lambda m: _MON_ABBR[m.group(1).lower()], s)
    s = re.sub(rf"(?<=\d)(st|nd|rd|th)?\s+{mon}\b",
               lambda m: f"{m.group(1) or ''} {_MON_ABBR[m.group(2).lower()]}", s)

    # Phone numbers: a leading 0 or +, at least 8 digits in groups.
    s = re.sub(r"(?<![\w.])(?:\+\d{1,3}[\s-]?)?\(?0?\d{1,4}\)?(?:[\s-]\d{2,4}){2,3}\b",
               lambda m: _phone_words(m.group(0))
               if (m.group(0).lstrip("(").startswith(("0", "+")) and len(re.sub(r"\D", "", m.group(0))) >= 8)
               else m.group(0), s)

    # Times: 10:30, 9:05am, 3 pm, 14:00.
    s = re.sub(r"\b(\d{1,2}):(\d{2})\s*([ap])\.?m\.?\b",
               lambda m: _time_words(int(m.group(1)), int(m.group(2)), m.group(3) + "m"), s, flags=re.I)
    s = re.sub(r"\b(\d{1,2}):(\d{2})\b(?!:)", lambda m: _time_words(int(m.group(1)), int(m.group(2))), s)
    s = re.sub(r"\b(\d{1,2})\s*([ap])\.?m\.?\b", lambda m: f"{m.group(1)} {m.group(2).upper()}M", s, flags=re.I)

    # Versions and ranges.
    s = re.sub(r"\bv(?=\d+\.\d)", "version ", s)
    s = re.sub(r"\b\d+(?:\.\d+){2,}\b", lambda m: " point ".join(m.group(0).split(".")), s)
    s = re.sub(r"(?<![\w.])(\$?\d+(?:\.\d+)?)\s?[-–]\s?(\d+(?:\.\d+)?)(?![\w.-])", r"\1 to \2", s)

    # Units after a number.
    for u, w in sorted(_UNITS.items(), key=lambda kv: -len(kv[0])):
        s = re.sub(rf"(?<=\d)\s?{re.escape(u)}(?![A-Za-z])", w, s)
    s = re.sub(r"(?<=\d)x(?=\d)", " by ", s)
    s = re.sub(r"(?<=\d)x\b", " times", s)

    # Abbreviations and symbols.
    for pat, rep in _ABBR:
        s = re.sub(pat, rep, s, flags=re.I)
    s = re.sub(r"#(?=\d)", "number ", s)
    s = re.sub(r"[~≈]\s?(?=\$?\d)", "about ", s)
    s = re.sub(r"\s?(?:->|→|⟶|=>)\s?", " to ", s)
    s = re.sub(r"\s?(?:<-|←)\s?", " from ", s)
    s = re.sub(r"\s&\s|&", " and ", s)
    s = re.sub(r"(?<=\w)\s?\+\s?(?=\w)", " plus ", s)
    s = re.sub(r"(?<=\w)\s?=\s?(?=\w)", " equals ", s)
    s = re.sub(r"\b([a-z]{2,})/(?=[a-z]{2,}\b)", r"\1 or ", s)          # yes/no, and/or
    s = re.sub(r"(?<=[A-Za-z0-9])/(?=[A-Za-z0-9])", " ", s)              # A/B, TCP/IP, 24/7
    s = re.sub(r"\s?@\s?(?=\w)", " at ", s)
    s = s.replace("…", "...")
    # Parentheses and brackets become a spoken aside: commas give the voice the pause.
    s = re.sub(r"\s*[(\[]\s*", ", ", s)
    s = re.sub(r"\s*[)\]]\s*(?=[.,;:!?])", "", s)
    s = re.sub(r"\s*[)\]]\s*", ", ", s)
    # Anything left that the voice would read out or stumble on.
    s = re.sub(r"[*_#`|<>{}\\^~]+", " ", s)
    s = re.sub(r"\s+([.,;:!?])", r"\1", s)
    s = re.sub(r"([,;:])(?:\s*[,;:])+", r"\1", s)
    s = re.sub(r"^[,;:\s]+", "", s)
    return re.sub(r"\s{2,}", " ", s).strip()


# Pauses after a chunk, in seconds, by how it ends. A person barely pauses at a comma and takes a
# breath between sentences; the engines' own padding (~0.3 s before, ~0.45 s after) was the same everywhere.
PAUSES = {"...": 0.45, "?": 0.38, "!": 0.34, ".": 0.32, ":": 0.26, ";": 0.22, ",": 0.14, "": 0.10}


def pause_after(chunk: str) -> float:
    c = chunk.rstrip().rstrip("\"')]")
    for end in ("...", "?", "!", ".", ":", ";", ","):
        if c.endswith(end):
            return PAUSES[end]
    return PAUSES[""]


def trim_silence(pcm: np.ndarray, rate: int, lead: bool, tail: bool,
                 threshold: float = 0.008, keep_lead: float = 0.03, keep_tail: float = 0.05) -> np.ndarray:
    """Cut the engine's silent padding, keeping a few milliseconds so words never start abruptly."""
    if pcm.size == 0:
        return pcm
    loud = np.flatnonzero(np.abs(pcm) > threshold)
    if loud.size == 0:
        return pcm[:0] if (lead and tail) else pcm
    start = max(0, loud[0] - int(keep_lead * rate)) if lead else 0
    end = min(pcm.size, loud[-1] + int(keep_tail * rate)) if tail else pcm.size
    return pcm[start:end]


def silence(seconds: float, rate: int) -> np.ndarray:
    return np.zeros(int(seconds * rate), np.float32)


def paced(segments, chunk: str, rate: int, threshold: float = 0.008, keep_tail: float = 0.05):
    """One chunk's audio, streamed as the engine makes it, with the engine's silent padding cut at the
    two ends and one pause after it that follows the chunk's punctuation.

    Breeze, Ming and the Mac voices stream a sentence in ~0.5 s pieces. Before v0.9.2 every piece was
    trimmed on its own and followed by a full-stop pause (0.32 s), so a sentence played as half-second
    bursts with gaps. Now the pieces join seamlessly: only the very start is trimmed, and a quiet run at
    the end of what has arrived is held back until more sound follows it (then it is a pause inside the
    sentence and is played as is) or the engine finishes (then it is padding and is cut)."""
    started = False
    held = np.zeros(0, np.float32)
    for pcm in segments:
        pcm = np.asarray(pcm, np.float32).reshape(-1)
        if not started:
            pcm = trim_silence(pcm, rate, lead=True, tail=False)
            if pcm.size == 0 or np.abs(pcm).max() <= threshold:
                continue   # all silence so far: keep looking for the first sound
            started = True
        buf = np.concatenate([held, pcm])
        loud = np.flatnonzero(np.abs(buf) > threshold)
        if loud.size == 0:
            held = buf
            continue
        cut = min(buf.size, loud[-1] + 1 + int(keep_tail * rate))
        if cut:
            yield buf[:cut]
        held = buf[cut:]
    if started:
        yield silence(pause_after(chunk), rate)


class Pacer:
    """Where to wait when the voice is slower than real time (v0.9.2).

    Breeze makes speech at 0.85-1.6x real time on a 24 GB M4 Air (slower next to the talker and once the
    fanless Mac is warm). Streaming such a voice straight out stutters mid-sentence. The pacer holds back
    the start of each sentence until enough of it exists that, at the speed measured on the last
    sentences, the rest arrives before the speaker runs dry. Any wait falls between sentences, where a
    pause sounds natural, instead of inside words. A voice faster than real time is never held.
    It errs long: a slightly later sentence start is better than a break inside a word."""

    PRIOR_RTF = {"breeze": 1.3, "ming": 0.6, "mac": 0.05}
    PRIOR_CPS = 13.0   # characters a second of speech (Breeze and Ming, 8-9 Dec 2026)

    def __init__(self):
        self.rtf: dict[str, float] = {}
        self.last: dict[str, float] = {}
        self.cps: dict[str, float] = {}

    def need_s(self, voice: str, text: str, buffered_s: float) -> float:
        """Seconds of this sentence to have ready before it starts playing (0 = play at once)."""
        p = voice.split(":", 1)[0]
        r = max(self.rtf.get(p, self.PRIOR_RTF.get(p, 1.0)), self.last.get(p, 0.0))
        if r <= 0.95:
            return 0.0
        r = max(r, 1.0) * 1.1   # speed varies within a sentence
        est = len(text) / self.cps.get(p, self.PRIOR_CPS)
        # Produced P seconds before playing, the rest needs (est - P) * r seconds and plays in est - P + buffered:
        # P >= est * (1 - 1/r) - buffered / r keeps it ahead; +0.25 s for the timing noise.
        return max(0.0, est * (1 - 1 / r) - buffered_s / r + 0.25)

    def observe(self, voice: str, tts_s: float, speech_s: float, chars: int = 0) -> None:
        if speech_s < 0.8:
            return   # too short to say anything about speed
        p = voice.split(":", 1)[0]
        r = tts_s / speech_s
        self.last[p] = r
        self.rtf[p] = r if p not in self.rtf else 0.6 * self.rtf[p] + 0.4 * r
        if chars:
            c = chars / speech_s
            self.cps[p] = c if p not in self.cps else 0.7 * self.cps[p] + 0.3 * c


def gate(pieces, need_s: float, rate: int):
    """Hold the first `need_s` seconds of a stream back, then release them at once and pass the rest on."""
    pending: list[np.ndarray] = []
    got = 0.0
    for p in pieces:
        if got >= need_s and not pending:
            yield p
            continue
        pending.append(p)
        got += p.size / rate
        if got >= need_s:
            yield np.concatenate(pending)
            pending = []
    if pending:
        yield np.concatenate(pending)


# v0.10.3: the end-of-speech wait adapts to what was said. After 0.2 s of quiet the turn so far is transcribed
# (on the GPU thread, ~0.25 s); a finished-sounding request ends the turn when that is done (0.35 s at the earliest), a trailing "um", "and", "so" or a
# bare "Hey Juno" waits longer (EOS_HESITANT_MS) for the rest.
EOS_EARLY_MS = 200       # start transcribing after this much quiet
EOS_MIN_MS = 350         # and end a finished-sounding turn no sooner than this
EOS_HESITANT_MS = 1000
_HESITANT_END = re.compile(
    r"(\b(um+|uh+|er+|erm|hmm+|mm+|ah|like|so|and|but|or|because|cause|then|to|the|a|an|my|your|of|with|for|if|"
    r"that|which|is|was|are|about|maybe|well|also|plus|in|on|at|from|into|what|how|when|where|who|can|could|"
    r"would|should|i|i'm|we|let's|please|just)|[,\-–—]|\.\.\.|…)\W*$", re.I)
_NAME_ONLY = re.compile(r"^\W*((hey|hi|hello|ok|okay|so|um+|uh+)\W+)*(juno|aria)?\W*$", re.I)


def sounds_unfinished(text: str) -> bool:
    """True when a turn transcribed after a short pause probably isn't over yet ('Remind me to, um')."""
    t = (text or "").strip()
    if not t:
        return True
    return bool(_NAME_ONLY.match(t) or _HESITANT_END.search(t))
