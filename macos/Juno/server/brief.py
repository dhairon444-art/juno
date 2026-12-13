"""v0.18 talker + analyst (owner's idea, 12 Dec 2026): the light talker answers every turn and speaks from a short
running brief that an analyst keeps up to date behind it.

The brief is a handful of labelled lines (TOPIC, OWNER, FACTS, OPEN, NEXT, EXPLAIN, AVOID, CHECK), at most ~180
tokens. The analyst never rewrites it whole: it writes only the lines that changed, one per line, then END
(the topic map's change-line idea), so a refresh is ~40-80 output tokens.

Two analysts write it:
  - CloudAnalyst (Claude Haiku 5.5 by default, or Gemini): a thread, fired as soon as the owner's turn is
    transcribed. A newer turn replaces a request still in flight; its answer is dropped. No GPU, no memory bandwidth.
  - local_steps(): the talker model itself, as an idle job on the GPU thread, stepped only while nobody speaks
    (the topic map's gating). Used when the cloud is off, offline, has no key or failed.

The talker sees only a short note built from the brief (TOPIC, OPEN, NEXT, EXPLAIN, AVOID), appended to the
owner's words. On a new subject (the owner's words are far from the brief's TOPIC) the note is replaced by the
new-topic rule: a short answer, then one question that draws the owner out.
"""
from __future__ import annotations

import re
import threading
import time

FIELDS = ("TOPIC", "OWNER", "FACTS", "OPEN", "NEXT", "EXPLAIN", "AVOID", "CHECK")
TALKER_FIELDS = ("TOPIC", "OPEN", "NEXT", "EXPLAIN", "AVOID")
MAX_FIELD_CHARS = 140
MAX_AGE_TURNS = 2          # a brief older than this many owner turns is not shown to the talker
MAX_HISTORY_CHARS = 5000   # what the analyst reads of the conversation

ANALYST_SYSTEM = (
    "You are the analyst behind a voice assistant called {name}. A light, fast model does the talking; you keep a "
    "short brief it speaks from. Read the brief and the latest turns, then write ONLY the lines that should change, "
    "one per line, then END. Line format: LABEL: text. Labels:\n"
    "TOPIC: what the talk is about now, and the current sub-question (at most 12 words)\n"
    "OWNER: what the user wants, prefers or has ruled out\n"
    "FACTS: key facts and numbers already established in the talk (only ones actually said)\n"
    "OPEN: questions still open, separated by ' · '\n"
    "NEXT: the single most useful thing to ask or say next, to draw the user out or move them on\n"
    "EXPLAIN: if they ask why or how, the gist of a clear explanation in a few words\n"
    "AVOID: what not to repeat (already said) or not to do\n"
    "CHECK: a claim that should be verified before it is stated as fact\n"
    "If the latest user turn is about a different subject, rewrite TOPIC, OPEN, NEXT and EXPLAIN for the new subject "
    "and clear FACTS and CHECK lines that belong to the old one.\n"
    "Rules: each line under 25 words. Plain words, no markdown. Write 'LABEL: -' to clear a line. Never invent facts "
    "the talk did not contain; put doubtful ones on CHECK. If nothing changed, write only END."
)

NEW_TOPIC_NOTE = ("(New subject, no notes yet: answer in one or two short sentences, then ask one question that "
                  "draws out what they need. Don't read this note out.)")
# v0.18, 13 Dec test: "Explain how a heat pump works" got two sentences and a question under the rule above. A request
# that asks for an explanation gets a real one; the short lead still comes first.
DEPTH_NOTE = ("(New subject, no notes yet: they asked for an explanation, so give a clear one in a few sentences, "
              "then one question about what they want next. Don't read this note out.)")
_DEPTH_ASK = re.compile(r"\b(explain|tell me about|how (does|do|did|is|are|can)|why (does|do|did|is|are)|walk me "
                        r"through|what is the history|describe)\b", re.I)
LEAD_RULE = "Begin with one short spoken sentence of under ten words."

_LINE = re.compile(r"^\s*([A-Z]{4,7})\s*:\s*(.*?)\s*$")


class Brief:
    def __init__(self) -> None:
        self.f: dict[str, str] = {}
        self.turn = 0          # the owner turn the brief was last updated after
        self.version = 0
        self.by = ""           # "cloud" or "local"
        self.ms = 0.0

    def empty(self) -> bool:
        return not any(self.f.values())

    def apply(self, text: str, turn: int, by: str, ms: float = 0.0) -> int:
        """Apply change lines; returns how many lines changed."""
        n = 0
        for ln in (text or "").splitlines():
            if ln.strip().upper().startswith("END"):
                break
            m = _LINE.match(ln)
            if not m or m.group(1) not in FIELDS:
                continue
            k, v = m.group(1), m.group(2).strip().strip('"')
            v = "" if v in ("-", "none", "None", "nothing") else v[:MAX_FIELD_CHARS]
            if self.f.get(k, "") != v:
                self.f[k] = v
                n += 1
        if n:
            self.version += 1
            self.turn, self.by, self.ms = turn, by, ms
        return n

    def render(self, fields=FIELDS) -> str:
        return "\n".join(f"{k}: {self.f[k]}" for k in fields if self.f.get(k))

    def topic(self) -> str:
        return self.f.get("TOPIC", "")

    def new_subject(self) -> None:
        """v0.19.1: the owner changed subject: drop the old subject's lines (what they want and avoid stays)."""
        # TOPIC, NEXT, EXPLAIN and CHECK go; what they want, facts, open questions and AVOID stay (a follow-up that
        # looked new loses little, and the analyst rewrites the topic lines from the talk on its next pass).
        self.f = {k: v for k, v in self.f.items() if k in ("OWNER", "FACTS", "OPEN", "AVOID")}


def talker_note(brief: Brief, owner_turn: int, new_topic: bool, text: str = "") -> str:
    """The note appended to the owner's words for the talker (after a blank line, in brackets, as other hints)."""
    if new_topic or brief.empty() or owner_turn - brief.turn > MAX_AGE_TURNS:
        rule = DEPTH_NOTE if _DEPTH_ASK.search(text or "") else NEW_TOPIC_NOTE
        return f"\n\n{rule[:-1]} {LEAD_RULE})"
    body = "; ".join(f"{k.lower()}: {brief.f[k]}" for k in TALKER_FIELDS if brief.f.get(k))
    return (f"\n\n(Notes from your analyst, to use in your own words and never read out: {body}. "
            f"{LEAD_RULE} End with the next question when it fits.)")


_FOLLOW = re.compile(r"^\W*(and|but|so|also|then|why|how come|what about|it|that|this|they|those|he|she|ok(ay)?|yes|"
                     r"yeah|no|sure|right|really|more|go on|tell me more|(is|does|did|can|could|would|will|was|are) "
                     r"(it|that|this|they|those)|which (one|is|of))\b", re.I)
_STOP = {"the", "a", "an", "and", "or", "of", "to", "in", "on", "for", "is", "are", "what", "how", "can", "you",
         "me", "my", "i", "it", "do", "does", "about", "with", "should", "would", "could", "tell", "now", "your",
         "there", "this", "that", "some", "any", "give", "one", "get", "want", "like", "know", "quick", "idea"}
_REF_END = re.compile(r"\b(there|then|that|it|them|those|this one|that one)\W*$", re.I)   # "...food there?"
SAME_SIM = 0.6   # bge-small, 13 Dec 2026 (19 pairs): new subjects 0.36-0.59, follow-ups 0.48-0.88: only a clear match counts


def _content(t: str) -> set[str]:
    return {w for w in re.findall(r"[a-z']+", (t or "").lower()) if w not in _STOP and len(w) > 2}


def is_new_topic(text: str, brief: Brief, embed=None, prev: str = "") -> bool:
    """The owner moved to another subject. v0.19.1: stricter, because treating a new subject as the same one makes the
    talker speak from notes about something else (the 13 Dec run kept 'dinner ideas' through sleep tips and the
    Sydney Opera House). Same subject only when the words start like a follow-up ("why?", "is it cheaper?"), are close
    to the brief's TOPIC or the owner's previous words (bge-small >= SAME_SIM), or share a content word with them."""
    refs = [x for x in (brief.topic(), prev) if x]
    if not refs:
        return True
    words = re.findall(r"[a-z']+", text.lower())
    if len(words) < 4 or _FOLLOW.search(text) or _REF_END.search(text):
        return False
    if embed is not None:
        try:
            v = embed([text] + refs)
            if max(float(v[0] @ v[i]) for i in range(1, len(refs) + 1)) >= SAME_SIM:
                return False
        except Exception:
            pass
    mine = _content(text)
    return bool(mine) and not any(mine & _content(r) for r in refs)


def analyst_input(brief: Brief, turns: list[tuple[str, str]], max_chars: int = MAX_HISTORY_CHARS) -> str:
    """turns: (role, text) oldest first. The newest turns are kept in full, up to MAX_HISTORY_CHARS."""
    out, n = [], 0
    for role, text in reversed(turns):
        t = re.sub(r"\s+", " ", text).strip()
        if not t:
            continue
        line = f"{'User' if role == 'user' else 'Assistant'}: {t[:1200]}"
        if n + len(line) > max_chars:
            break
        out.append(line)
        n += len(line)
    cur = brief.render() or "(empty: this is the start of the talk)"
    return f"Current brief:\n{cur}\n\nLatest turns, oldest first:\n" + "\n".join(reversed(out)) + "\n\nChanges:"


class CloudAnalyst:
    """One request at a time; a newer submit() replaces the one in flight (its answer is ignored)."""

    def __init__(self, provider: str, model: str, key: str, name: str, on_result, on_fail, timeout: float = 12.0):
        from cloud import CloudBrain
        self.brain = CloudBrain(provider, model, key)
        self.provider, self.model, self.name = provider, model, name
        self.on_result, self.on_fail, self.timeout = on_result, on_fail, timeout
        self.gen = 0
        self.lock = threading.Lock()
        self.fails = 0
        self.calls = 0
        self.tokens = [0, 0]

    def submit(self, brief: Brief, turns: list[tuple[str, str]], turn_no: int) -> int:
        with self.lock:
            self.gen += 1
            g = self.gen
        prompt = analyst_input(brief, turns)
        threading.Thread(target=self._run, args=(g, prompt, turn_no), name="juno-analyst", daemon=True).start()
        return g

    def cancel(self) -> None:
        with self.lock:
            self.gen += 1

    def _run(self, g: int, prompt: str, turn_no: int) -> None:
        t0 = time.monotonic()
        out = []
        try:
            for piece in self.brain.stream(ANALYST_SYSTEM.format(name=self.name), [{"role": "user", "content": prompt}],
                                           max_tokens=260):
                if g != self.gen:
                    return   # replaced by a newer turn: stop reading and drop it
                out.append(piece)
                if time.monotonic() - t0 > self.timeout:
                    raise TimeoutError(f"no answer within {self.timeout:.0f}s")
                if "END" in "".join(out[-3:]):
                    break
        except Exception as exc:
            if g == self.gen:
                self.fails += 1
                self.on_fail(exc)
            return
        if g != self.gen:
            return
        self.fails = 0
        self.calls += 1
        i, o = self.brain.usage
        self.tokens[0] += i
        self.tokens[1] += o
        self.on_result("".join(out), turn_no, (time.monotonic() - t0) * 1000)


def local_steps(lm, tok, brief: Brief, turns, turn_no: int, name: str, quiet, alive, done, chunk: int = 48,
                max_tokens: int = 110):
    """The talker as analyst: a generator stepped by the GPU thread's idle queue, one small step at a time, only
    while quiet() (Juno silent and the owner not speaking). done(text, turn_no, gpu_ms) gets the change lines."""
    import mlx.core as mx
    from mlx_lm.generate import generate_step
    from mlx_lm.models.cache import make_prompt_cache
    from mlx_lm.sample_utils import make_sampler
    while not quiet():
        if not alive():
            return
        yield
    # v0.19.1: a shorter view of the talk (2,400 characters) so a refresh fits the pause between turns on the Mac.
    msgs = [{"role": "user", "content": ANALYST_SYSTEM.format(name=name) + "\n\n" + analyst_input(brief, turns, 2400)}]
    try:
        toks = list(tok.apply_chat_template(msgs, add_generation_prompt=True, tokenize=True, enable_thinking=False))
    except TypeError:
        toks = list(tok.apply_chat_template(msgs, add_generation_prompt=True, tokenize=True))
    cache = make_prompt_cache(lm)
    busy = 0.0
    pos = 0
    while pos < len(toks) - 1:
        if not alive():
            return
        if not quiet():
            yield
            continue
        t_ = time.perf_counter()
        end = min(len(toks) - 1, pos + chunk)
        lm(mx.array([toks[pos:end]]), cache=cache)
        arrs = []
        for c in cache:
            s = c.state
            arrs += [a for a in (s if isinstance(s, (list, tuple)) else [s]) if isinstance(a, mx.array)]
        mx.eval(arrs)
        busy += time.perf_counter() - t_
        pos = end
        yield
    text = ""
    gen = generate_step(mx.array(toks[-1:]), lm, prompt_cache=cache, max_tokens=max_tokens,
                        sampler=make_sampler(temp=0.3))
    eos = set(getattr(tok, "eos_token_ids", None) or [tok.eos_token_id])
    out: list[int] = []
    while True:
        if not alive():
            return
        if not quiet():
            yield
            continue
        t_ = time.perf_counter()
        try:
            y, _ = next(gen)
        except StopIteration:
            break
        y = int(y)
        busy += time.perf_counter() - t_
        if y in eos:
            break
        out.append(y)
        text = tok.decode(out)
        if "END" in text[-6:]:
            break
        yield
    done(text, turn_no, busy * 1000)
