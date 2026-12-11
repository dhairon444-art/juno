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


# v0.10.2: anything that needs current or outside information (prices, deals, news, "check online", "look up",
# "find", "best ... near me", product comparisons) goes to the talker, which searches the web at once. The
# thinker only ever sees the compact results afterwards, if at all.
_WEB_ASK = re.compile(
    r"\b(check (it |that |this |them |those )?(online|on the (web|internet|net))|(go|get|hop|jump) (on|onto) the (web|internet|net)|"
    r"on the (web|internet)|(search|look|check|browse|find|see|shop|buy|order|book|get)\b[^.?!]{0,40}\bonline\b|"
    r"online (store|shop|deals?|prices?|stores|shops)|search (the web|online|google|for)|web search|google (it|that|this|for)?|"
    r"look (it |that |this |them |those )?up|look for|find (me |out |us )?|where (can|do|could|should) (i|we) (buy|get|find|order)|"
    r"near me|nearby|close to me|around here|open now|opening hours|in stock)\b", re.I)
_MONEY = re.compile(
    r"\b(prices?|pricing|priced|costs?|costing|cheap(er|est)?|affordable|expensive|deals?|discounts?|bargains?|"
    r"on sale|for sale|sales?|coupons?|promo( code)?s?|fees?|rates?|quotes?|"
    r"(mobile|phone|data|internet|nbn|broadband|sim|prepaid|postpaid|energy|electricity|health|insurance) (plans?|deals?|providers?)|"
    r"sim( cards?)?|providers?|carriers?|telcos?|how much (does|do|would|will|is|are) [^.?!]{0,40}\b(cost|charge|go for|sell for))\b", re.I)
_CURRENT = re.compile(
    r"\b(news|headlines?|latest|this week'?s?|today'?s (news|price|rate|weather|score)|right now|at the moment|currently|"
    r"weather|forecast|stock price|share price|exchange rate|score|traffic|release date|just (came out|released|announced)|"
    r"reviews? (of|for|on)|top[- ]rated|best[- ]rated)\b", re.I)
# "Why do interest rates affect house prices?": an explanation, not a lookup (unless they ask to check online).
_EXPLAIN = re.compile(r"^\W*((uh+|um+|so|hey|juno|ok(ay)?)[\s,.!]+)*(why|explain|how (does|do|did|come|can|could|would|should))\b", re.I)
_SHOP = re.compile(r"\b(best|cheapest|good|top|which|compare|comparison|vs\.?|versus|recommend)\b[^.?!]{0,60}"
                   r"\b(phones?|laptops?|tablets?|headphones|earbuds|tvs?|cars?|plans?|deals?|providers?|brands?|products?|"
                   r"models?|cameras?|monitors?|routers?|banks?|cards?|insurers?|gyms?|restaurants?|cafes?|hotels?|flights?)\b", re.I)
# Not the web: the user's own things (their tools answer), or an explicit request for the research tool.
_OWN = re.compile(r"\b(my|our) ([\w-]+ ){0,2}(files?|folders?|documents?|docs|notes?|screen|tabs?|browser|calendar|reminders?|"
                  r"emails?|mail|inbox|messages?|photos?|downloads|desktop|vault|journal|habits?|day)\b|"
                  r"\b(on|in) (my|this) (mac|computer|laptop)\b|\b(file|folder|document|note) (called|named)\b", re.I)
_RESEARCH = re.compile(r"\b(research|deep dive|dig into|look into)\b", re.I)
_MATH = re.compile(r"\d\s*(%|percent|per ?cent|[-+*/x×÷^])\s*(of\s*)?\d", re.I)


def needs_web(text: str) -> bool:
    """Current or outside information: answer by searching first (talker + web_search), never from memory."""
    t = (text or "").strip()
    if not t or t.startswith("(") or _OWN.search(t) or _RESEARCH.search(t) or _MATH.search(t):
        return False
    if _WEB_ASK.search(t):
        return True
    if _EXPLAIN.search(t):
        return False
    return bool(_MONEY.search(t) or _CURRENT.search(t) or _SHOP.search(t))


def web_ack(text: str) -> str:
    """The short line spoken straight away while the search runs."""
    t = text or ""
    if _MONEY.search(t) or re.search(r"\b(cheap|deal|buy|price|plan)", t, re.I):
        return "Checking prices now."
    if re.search(r"\b(news|headlines?|latest|announced|released)\b", t, re.I):
        return "Checking the latest now."
    if re.search(r"\b(weather|forecast)\b", t, re.I):
        return "Checking the forecast."
    if re.search(r"\b(near me|nearby|close to me|around here|open now|opening hours)\b", t, re.I):
        return "Looking nearby now."
    return "Checking online now."


def wants_figures(text: str) -> bool:
    """v0.10.3: the answer needs concrete figures (a price, a plan's cost, how much): worth reading a result page
    when the search snippets have none."""
    return bool(_MONEY.search(text or "") or re.search(r"\b(how much|cost|price|\$\d|dollars?|per month|a month|plans?)\b",
                                                       text or "", re.I))


def wants_comparison(text: str) -> bool:
    """A web request whose answer weighs several options (cheapest, best, compare): the thinker may help."""
    return bool(re.search(r"\b(best|cheapest|compare|comparison|versus|vs\.?|which (one|is|are|provider|plan|deal|of)|"
                          r"better|pros and cons|worth it)\b", text or "", re.I))


_FILLER = re.compile(
    r"\b(uh+|um+|er+|hmm+|mm+|like|okay|ok|so|just|please|hey|juno|actually|maybe|basically|kind of|sort of|i think|"
    r"can you|could you|would you|will you|i want you to|i need you to|i'?d like you to|go ahead and|let'?s|for me|"
    r"(go|get|hop|jump) (on|onto) the (web|internet|net)( and)?|on the (web|internet)|check (it |that |this )?online|"
    r"(search|look) (the web |online )?(for|up)|search (the web|online|google)|google|look up|check|"
    r"what'?s the holdup|hello|are you there|and)\b[\s,.!?]*", re.I)
_PRONOUN = re.compile(r"\b(it|that|those|these|them|this|one|ones|there|they)\b", re.I)
_QSTOP = set("the a an is are was were be to of in on at for or but with about what who when where why how do does did "
             "you your me i it that this there their they them can could would should will really tell sure true right "
             "yeah yes no not get got want need give giving gave go going which some any one ones has have had my our".split())


def _content(t: str) -> list[str]:
    ws = [w.rstrip(".'") for w in re.findall(r"[A-Za-z0-9$][A-Za-z0-9'.$+-]*", t)]
    # A spoken stutter ("gi giving") drops the broken start.
    ws = [w for i, w in enumerate(ws) if not (len(w) <= 3 and i + 1 < len(ws) and ws[i + 1].lower().startswith(w.lower())
                                              and ws[i + 1].lower() != w.lower())]
    return [w for w in ws if w.lower() not in _QSTOP and len(w) > 1]


def web_query(text: str, recent: list[str] | None = None, limit: int = 12) -> str:
    """A search query from the request itself plus the recent user turns when the request leans on them
    ("which one is cheapest?"). Rules only: used when the talker didn't write a query of its own."""
    core = _FILLER.sub(" ", text or "")
    core = re.sub(r"\b(\w+) \1\b", r"\1", core)                  # "gi giving", "the the"
    words = list(dict.fromkeys(_content(core)))
    vague = len(words) < 4 or bool(_PRONOUN.search(core))
    if vague or len(words) < 7:
        seen = {w.lower() for w in words}
        for prev in reversed(recent or []):
            pw = [w for w in _content(_FILLER.sub(" ", prev)) if w.lower() not in seen]
            if not pw or (not vague and not ({w.lower() for w in _content(prev)} & seen)):
                continue
            for w in pw:
                if w.lower() in seen:
                    continue
                if len(words) >= limit:
                    break
                words.append(w)
                seen.add(w.lower())
            if len(words) >= limit:
                break
    return " ".join(words[:limit]).strip() or (text or "").strip()[:80]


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
    if needs_web(t) and not CAL.search(t) and len(_THEN.findall(t)) < 2:
        return TALKER, "web", "needs current information: search first"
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
