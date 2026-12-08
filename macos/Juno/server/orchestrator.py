"""v0.10 orchestrator: classify each request before any brain runs, and name what Juno is doing.

classify() decides the route for a turn: the talker alone (simple facts, chit-chat, quick actions, Reminders
and Calendar) or the thinker (multi-step reasoning, research, planning, long writing). Rules settle most
requests in well under a millisecond; only the unclear middle ("why is the sky blue?" vs "why do interest
rates move house prices?") asks the talker itself, as ONE forward pass that compares the logits of two
letters. That pass reuses a cached instruction prefix, so it processes only the request's ~20-40 tokens
(~40-90 ms on the M4 Air) and never touches the thinker.

heading_for_call()/heading_for_result() turn the real tool calls into the short line shown under the voice
line ("Reading your calendar", "Searching the web: Power BI jobs", "Comparing 4 sources"). No model call.
"""
from __future__ import annotations

import re
import time
from urllib.parse import urlparse

TALKER, THINKER = "talker", "thinker"

# "Think harder" (or similar) on its own re-asks the last question with the thinker.
THINK_HARDER = re.compile(
    r"\b(think (harder|it through|carefully|deeply|more|again|properly|about (it|that|this) (more|properly|again|harder))|"
    r"use (the|your) (thinker|deeper|bigger|best|smart(er)?|big) (brain|model)|use the thinker|"
    r"deep dive|in depth|take your time|give (it|that) (more|some) thought|be more thorough|thorough(ly)?|best answer)\b", re.I)
_OVERRIDE_ONLY = re.compile(
    r"^\W*(ok(ay)?|hmm+|no|well|juno|please|can you|could you|now|so)?[\s,.!]*(please )?"
    r"(think (harder|it through|carefully|deeply|more|again|properly)( about (it|that|this))?|"
    r"(give (it|that) (more|some) thought)|be more thorough|use the thinker|try (again|harder) and think)"
    r"( on (it|that|this))?( please)?\W*$", re.I)
QUICK_ASK = re.compile(r"\b(quick(ly)? answer|answer quickly|just (quickly|briefly)|short answer|in (a|one) (word|sentence)|"
                       r"don'?t overthink|no need to think)\b", re.I)

_GREETING = re.compile(r"^\W*(hi|hey|hello|yo|thanks|thank you|cheers|ok(ay)?|cool|nice|great|awesome|bye|good (morning|"
                       r"afternoon|evening|night)|how are you|how'?s it going|what'?s up|that'?s (funny|great|cool|nice|good)|"
                       r"lol|haha|sure|yes|yeah|no|nope|got it|i see|never ?mind)\b", re.I)
_FEELING = re.compile(r"^\W*i'?m (feeling |so |really |a bit |kind of )?(tired|happy|sad|stressed|bored|excited|anxious|"
                      r"great|good|fine|okay|ok|exhausted|hungry|sleepy|nervous|down)\b|^\W*i feel\b", re.I)
CAL = re.compile(r"\b(calendar|reminders?|remind me|meeting|appointment|schedule[ds]?|events?|agenda|to-?do|todo|"
                 r"due (today|tomorrow)|what'?s (on|up) (for )?(today|tomorrow|this week)|am i free|my day)\b", re.I)
_ACTION = re.compile(r"^\W*((uh+|um+|ok(ay)?|so|hey|juno|please|can you|could you|would you|will you|just)[\s,.!]+)*"
                     r"(open|close|quit|launch|play|pause|resume|skip|stop|mute|unmute|set|turn|switch|show|find|search|"
                     r"look up|google|add|create|delete|remove|move|send|email|text|message|call|start|run|save|read|"
                     r"note|remind|timer|alarm|volume|watch|look at)\b", re.I)
_FACT_Q = re.compile(r"^\W*((uh+|um+|so|hey|juno|ok(ay)?)[\s,.!]+)*(what('?s| is| are| was| were| does| do)|who('?s| is| was| "
                     r"wrote| invented| made| won)?|when('?s| is| was| did)|where('?s| is| was| are)|how (many|much|tall|old|far|"
                     r"long|big|high|deep|fast|do you (say|spell|pronounce))|which|is (it|there|that)|are there|does|did|can|"
                     r"define|definition of|spell|convert|translate|what'?s the (time|date|weather|capital|meaning))\b", re.I)
# Clearly a job for the thinker: several steps, research, a plan, a comparison or long writing.
_DEEP = re.compile(
    r"\b(research|look into|dig into|deep dive|compare|comparison|versus|vs\.?|pros and cons|trade-?offs?|"
    r"help me (decide|plan|think|figure|work out|choose|write|prepare)|plan (my|a|an|the|out)|itinerary|strategy|strategi[sz]e|"
    r"analy[sz]e|analysis|evaluate|critique|review (my|this)|feedback on|step[- ]by[- ]step|walk me through|break (it|this) down|"
    r"write (me )?(a|an|the|my) (\w+ )?(email|letter|essay|plan|story|poem|cover letter|proposal|report|script|function|"
    r"program|summary|post|bio|speech|resume|cv|article|blog)|draft (a|an|the|my)|rewrite|debug|prove|derive|"
    r"what would happen|figure out|root cause|diagnos\w*|business plan|budget for|optimi[sz]e|in detail|thoroughly)\b", re.I)
# Might need reasoning, might not: the talker decides (one forward pass).
_SOFT = re.compile(r"\b(why|how (does|do|did|come|can|could|would|should)|explain|should i|what if|is it (better|worth|"
                   r"a good idea)|which (is|one|should)|recommend|advice|suggest|calculate|work out|solve|best way)\b", re.I)
_LOOKUP = re.compile(r"\b(news|headlines|weather|forecast|temperature|score|stock price|share price|exchange rate|"
                     r"traffic|opening hours|what time|time is it)\b", re.I)
_THEN = re.compile(r"\b(and then|then|after that|and also|also)\b", re.I)


def classify_rules(text: str, action: bool) -> tuple[str | None, str, str]:
    """(route or None when unsure, kind, why). Pure rules, well under a millisecond."""
    t = (text or "").strip()
    if not t or t.startswith("("):
        return TALKER, "internal", "internal or empty"
    words = len(t.split())
    if QUICK_ASK.search(t):
        return TALKER, "override", "you asked for a quick answer"
    if THINK_HARDER.search(t):
        return THINKER, "override", "you asked to think harder"
    if _DEEP.search(t):
        kind = ("research" if re.search(r"\b(research|look into|dig into|deep dive)\b", t, re.I) else
                "planning" if re.search(r"\b(plan|itinerary|strategy|budget|decide|choose)", t, re.I) else
                "writing" if re.search(r"\b(write|draft|rewrite)\b", t, re.I) else "reasoning")
        return THINKER, kind, {"research": "research", "planning": "a plan", "writing": "long writing"}.get(kind, "needs reasoning")
    if len(_THEN.findall(t)) >= 2:
        return THINKER, "reasoning", "several steps"
    if CAL.search(t):
        return TALKER, "calendar", "Reminders or Calendar"
    if action or _ACTION.search(t):
        return TALKER, "action", "a quick action"
    if _LOOKUP.search(t) and words <= 30:
        return TALKER, "fact", "a quick lookup"
    if _GREETING.search(t) and words <= 12:
        return TALKER, "chat", "chit-chat"
    if _FEELING.search(t):
        return TALKER, "chat", "how you feel"
    if words > 45:
        return THINKER, "writing", "a long request"
    if _SOFT.search(t):
        return None, "unsure", "could need reasoning"
    if _FACT_Q.search(t) and words <= 16:
        return TALKER, "fact", "a simple fact"
    if words <= 14:
        return TALKER, "chat", "conversation"
    return None, "unsure", "longer request"


_CLASSIFY_PROMPT = (
    "Decide how to answer a spoken request to a voice assistant.\n"
    "Q = a quick spoken answer is enough: a simple fact, a definition, a short explanation of a common thing, "
    "chit-chat, a quick action.\n"
    "T = it needs careful thinking: several reasoning steps, weighing a real decision or trade-off, a plan, "
    "a calculation, or long writing.\n\n"
    "Request: \u0000\n\nAnswer with one letter, Q or T.")


class TalkerClassifier:
    """The talker's own judgement for unclear requests, as one forward pass over a cached prefix. GPU thread only."""

    def __init__(self, lm, tokenizer, make_cache, trim_cache, can_trim) -> None:
        self.lm, self.tok = lm, tokenizer
        self.make_cache, self.trim, self.can_trim = make_cache, trim_cache, can_trim
        self.cache = None
        self.prefix: list[int] = []
        self.ids = None

    def _render(self, text: str) -> list[int]:
        msgs = [{"role": "user", "content": _CLASSIFY_PROMPT.replace("\u0000", text)}]
        try:
            return list(self.tok.apply_chat_template(msgs, add_generation_prompt=True, tokenize=True, enable_thinking=False))
        except TypeError:
            return list(self.tok.apply_chat_template(msgs, add_generation_prompt=True, tokenize=True))

    def _setup(self) -> None:
        import mlx.core as mx
        a, b = self._render("alpha"), self._render("omega")
        n = 0
        while n < min(len(a), len(b)) and a[n] == b[n]:
            n += 1
        self.prefix = a[:n]
        self.cache = self.make_cache(self.lm)
        out = self.lm(mx.array([self.prefix]), cache=self.cache)
        mx.eval(out)
        enc = lambda s: self.tok.encode(s, add_special_tokens=False)
        self.ids = (enc("Q")[0], enc("T")[0])

    def warm(self) -> None:
        """Build the cached prefix ahead of the first unclear turn (the first call otherwise pays ~0.3 s)."""
        if self.cache is None:
            self._setup()

    def __call__(self, text: str) -> tuple[str, float, float]:
        """(route, P(thinker), ms)."""
        import mlx.core as mx
        t0 = time.perf_counter()
        if self.cache is None:
            self._setup()
        toks = self._render(text[:600])
        if toks[:len(self.prefix)] != self.prefix or not self.can_trim(self.cache):
            self.cache = None
            self._setup()
        try:
            logits = self.lm(mx.array([toks[len(self.prefix):]]), cache=self.cache)[0, -1]
            pair = mx.softmax(mx.array([logits[self.ids[0]], logits[self.ids[1]]]).astype(mx.float32))
            p_think = float(pair[1].item())
        finally:
            done = self.cache[0].offset if hasattr(self.cache[0], "offset") else None
            if done is not None and done > len(self.prefix):
                self.trim(self.cache, done - len(self.prefix))
        return (THINKER if p_think > 0.5 else TALKER), p_think, (time.perf_counter() - t0) * 1000


def classify(text: str, action: bool, talker_call=None) -> dict:
    """{'route', 'kind', 'why', 'by', 'ms', 'p'}: rules first, then the talker for unclear requests."""
    t0 = time.perf_counter()
    route, kind, why = classify_rules(text, action)
    res = {"route": route, "kind": kind, "why": why, "by": "rules", "p": None}
    if route is None:
        if talker_call is not None:
            try:
                r_, p_, _ = talker_call(text)
                res.update(route=r_, kind="reasoning" if r_ == THINKER else "fact", by="talker", p=round(p_, 2),
                           why="the talker judged it needs reasoning" if r_ == THINKER else "the talker judged a quick answer is enough")
            except Exception as exc:   # never let routing break a turn: quick answer
                res.update(route=TALKER, kind="fact", why=f"quick by default ({type(exc).__name__})")
        else:
            res.update(route=TALKER, kind="fact", why="quick by default")
    res["ms"] = round((time.perf_counter() - t0) * 1000, 1)
    return res


def override_only(text: str) -> bool:
    """'Think harder' on its own: re-ask the previous question with the thinker."""
    return bool(_OVERRIDE_ONLY.match(text or ""))


# ---------------- headings: what Juno is doing right now ----------------
def _short(s: str, n: int = 38) -> str:
    s = re.sub(r"\s+", " ", str(s or "")).strip().strip("\"'")
    return s if len(s) <= n else s[: n - 1].rstrip() + "…"


def _site(u: str) -> str:
    try:
        h = urlparse(u if "//" in u else "https://" + u).hostname or u
    except ValueError:
        h = u
    return h[4:] if h.startswith("www.") else h


_CALL_HEADINGS = {
    "list_running_apps": "Checking your open apps", "calendar_events": "Reading your calendar",
    "create_event": "Adding to your calendar", "move_event": "Moving the event", "delete_event": "Removing the event",
    "reminder_lists": "Reading your reminder lists", "list_reminders": "Checking your reminders",
    "add_reminder": "Adding a reminder", "complete_reminder": "Ticking off the reminder", "delete_reminder": "Removing the reminder",
    "search_conversations": "Searching past conversations", "read_conversation": "Reading an earlier conversation",
    "create_note": "Writing a note", "append_to_note": "Adding to the note", "read_browser_tabs": "Reading your browser tabs",
    "get_date_time": "Checking the time", "battery_status": "Checking the battery", "get_volume": "Checking the volume",
    "set_volume": "Setting the volume", "set_mute": "Muting", "music_now_playing": "Checking the music",
    "music_control": "Controlling the music", "list_shortcuts": "Reading your shortcuts", "mail_unread": "Checking your mail",
    "messages_unread": "Checking your messages", "send_email": "Preparing the email", "send_message": "Preparing the message",
    "watch_screen": "Watching your screen", "look_at_screen": "Looking at your screen", "look_at_image": "Looking at the image",
    "ask_choice": "Asking you", "save_as": "Saving the file", "set_voice": "Changing the voice", "set_brains": "Switching brains",
    "update_how_i_work": "Updating how I work", "open_source": "Opening the sources", "get_video_transcript": "Reading the video",
    "transcribe_video_audio": "Listening to the video", "extract_page": "Reading the page",
}


def heading_for_call(name: str, a: dict | None) -> str:
    a = a or {}
    q = a.get("query") or a.get("question") or a.get("queries") or ""
    if isinstance(q, list):
        q = ", ".join(str(x) for x in q[:2])
    if name == "web_search":
        return f"Searching the web: {_short(q)}" if q else "Searching the web"
    if name == "research":
        return f"Researching: {_short(q)}" if q else "Researching"
    if name == "web_search_and_open":
        return f"Opening results: {_short(q)}" if q else "Opening results"
    if name in ("read_page", "open_url"):
        urls = a.get("urls") or a.get("url") or []
        urls = [urls] if isinstance(urls, str) else list(urls)
        verb = "Reading" if name == "read_page" else "Opening"
        if len(urls) > 1:
            return f"{verb} {len(urls)} pages"
        return f"{verb} {_site(urls[0])}" if urls else f"{verb} the page"
    if name in ("open_app", "switch_to_app", "quit_app"):
        verb = {"open_app": "Opening", "switch_to_app": "Switching to", "quit_app": "Quitting"}[name]
        return f"{verb} {_short(a.get('name') or 'the app', 24)}"
    if name in ("find_files", "read_file", "open_file", "reveal_in_finder"):
        what = a.get("query") or a.get("name") or a.get("path") or ""
        what = what.rsplit("/", 1)[-1] if isinstance(what, str) else ""
        verb = {"find_files": "Looking for", "read_file": "Reading", "open_file": "Opening", "reveal_in_finder": "Showing"}[name]
        return f"{verb} {_short(what, 30)}" if what else f"{verb} your files"
    if name == "run_shortcut":
        return f"Running {_short(a.get('name') or 'the shortcut', 28)}"
    if name == "run_skill":
        return f"Using {_short(a.get('skill') or 'a skill', 28)}"
    return _CALL_HEADINGS.get(name, "Working on it")


def heading_for_result(name: str, result: dict) -> str | None:
    """A follow-up heading from what a tool returned, e.g. 'Comparing 4 sources'. None: keep the last one."""
    if not isinstance(result, dict) or not result.get("ok", True):
        return None
    n = 0
    for k in ("sources", "results", "items", "pages"):
        v = result.get(k)
        if isinstance(v, list):
            n = max(n, len(v))
    if not n:
        m = re.search(r"\b(\d+) (sources|results|pages)\b", str(result.get("summary") or ""))
        n = int(m.group(1)) if m else 0
    if name in ("web_search", "research", "read_page", "web_search_and_open") and n > 1:
        return f"Comparing {n} sources"
    if name == "calendar_events":
        return "Going through your day"
    return None


_SECTION = re.compile(r"^\s*(?:#{1,4}\s+|\*\*)([A-Z][^*\n#]{3,60}?)(?:\*\*)?:?\s*$")


def thought_headings(chunk: str) -> list[str]:
    """Section headers in the thinker's own reasoning ('**Weighing the options**', '## Plan')."""
    out = []
    for line in (chunk or "").splitlines():
        m = _SECTION.match(line)
        if m:
            out.append(_short(m.group(1).strip().rstrip(":"), 40))
    return out
