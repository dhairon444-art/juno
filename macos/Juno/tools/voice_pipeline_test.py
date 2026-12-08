"""Juno's voice, end to end: is it the same voice every reply, how soon does it start, and does it play
without gaps? (v0.9.2)

    python voice_pipeline_test.py                       # Breeze woman with the Best talker, 5 replies
    python voice_pipeline_test.py --voice ming:US_Emma  # Ming Emma
    python voice_pipeline_test.py --legacy              # the v0.9.1 way (voice designed per sentence,
                                                        #  0.32 s silence after every 0.5 s piece)
    python voice_pipeline_test.py --wav-dir DIR         # also save what each reply sounds like

Runs the app's own pieces on one thread, as the server does: the talker streams a reply
(mlx_lm.stream_generate), pop_sentence cuts it into chunks, the voice pack speaks each chunk and
speech_text.paced joins the audio, speech_text.Pacer decides how much of a sentence to have ready
before it plays. Playback is simulated from the moment the first audio exists:
a "gap" is time when the speaker would have had nothing to play (beyond the pauses Juno adds on
purpose). Measures per reply: talker first token, first audio after the talker starts, speech
real-time factor (synthesis seconds per second of speech) and the voice's median pitch; across
replies: how much the median pitch moves from sentence to sentence (a different speaker shows up as
several semitones).

Exit code 1 when a target is missed: sentence-to-sentence pitch spread (10th-90th percentile) over
3 semitones, or a median first audio over 1.2 s after the talker's first token (the app caches the
system prompt, so its first token comes ~0.3 s sooner than here: ~1.5 s after the talker starts).
Gaps are reported, not failed: on a 24 GB M4 Air Breeze runs at 0.85-1.6x real time, so a long
reply can still wait briefly between sentences (speech_text.Pacer keeps the waits out of sentences).
    python voice_pipeline_test.py --text "..." --wav-dir DIR   # one fixed reply, to compare voices by ear
GPU-heavy (talker + voice, ~9 GB): run with Juno quit.
"""
from __future__ import annotations

import argparse
import json
import sys
import time
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "server"))
sys.path.insert(0, str(HERE))

PROMPTS = [
    "Hey, can you recap what I should focus on today?",
    "What's a good way to prepare for a job interview tomorrow?",
    "Tell me something interesting about octopuses.",
    "I'm feeling a bit stressed about money this month. Any advice?",
    "Explain in a few sentences how a heat pump works.",
]
RATE = 24000


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("--voice", default="breeze:female")
    p.add_argument("--talker", default="mlx-community/gemma-4-e4b-it-4bit")
    p.add_argument("--replies", type=int, default=len(PROMPTS))
    p.add_argument("--max-tokens", type=int, default=160)
    p.add_argument("--legacy", action="store_true", help="v0.9.1 behaviour, for a before/after")
    p.add_argument("--wav-dir", default="")
    p.add_argument("--json", default="")
    p.add_argument("--text", default="", help="speak this reply instead of asking the talker (same text for every voice)")
    a = p.parse_args()

    import mlx.core as mx
    from mlx_lm import load as load_lm, stream_generate
    from mlx_lm.sample_utils import make_sampler

    import speech_text
    import voice_packs
    from juno_server import SPOKEN_STYLE, clean_for_speech, pop_sentence
    from voice_metrics import median_f0, semitones, write_wav

    support = Path(a.wav_dir or "/tmp") / ".voice_test_support"
    packs = voice_packs.PackVoices(support, emit=lambda *x: None)
    paced = speech_text.paced
    pacer = speech_text.Pacer()
    if a.legacy:
        paced = legacy_paced
        if a.voice.startswith("breeze:"):
            arg = a.voice.split(":", 1)[1]

            def legacy_breeze(m, arg_, text):   # v0.9.1: the voice designed from its description per sentence
                for r in m.generate(text=text, voice="S0", instruct=voice_packs.BREEZE_VOICES[arg_], stream=True,
                                    streaming_interval=0.5):
                    yield np.array(r.audio, dtype=np.float32).reshape(-1)
            packs._breeze = legacy_breeze
    t = time.time()
    lm, tok = load_lm(a.talker)
    t_lm = time.time() - t
    t = time.time()
    packs.ensure(a.voice)   # loads and warms, as the app does at startup
    t_voice = time.time() - t
    for _ in stream_generate(lm, tok, "Hello", max_tokens=2):
        pass
    print(f"talker {a.talker.split('/')[-1]} loaded in {t_lm:.1f}s, voice {a.voice} in {t_voice:.1f}s "
          f"({'v0.9.1 legacy' if a.legacy else 'v0.9.2'}), active {mx.get_active_memory() / 1e9:.1f} GB", flush=True)

    rows, f0s, chunk_f0 = [], [], []
    mid_gaps = [0.0]
    sampler = make_sampler(temp=0.7, top_p=0.9)
    for i, prompt in enumerate(PROMPTS[: 1 if a.text else a.replies]):
        msgs = [{"role": "system", "content": SPOKEN_STYLE}, {"role": "user", "content": prompt}]
        try:
            ids = tok.apply_chat_template(msgs, add_generation_prompt=True, enable_thinking=False)
        except TypeError:
            ids = tok.apply_chat_template(msgs, add_generation_prompt=True)
        t0 = time.monotonic()
        tok1 = None
        first_audio = None
        play_until = None   # when the simulated speaker runs out of audio
        gaps, gap_n = 0.0, 0
        heard: list[np.ndarray] = []
        speech_s, tts_s, chunks = 0.0, 0.0, 0
        buf, spoken = "", []

        def speak(chunk: str):
            nonlocal first_audio, play_until, gaps, gap_n, speech_s, tts_s, chunks
            chunk = clean_for_speech(chunk)
            if not chunk:
                return
            chunks += 1
            ts = time.monotonic()
            mine = []
            stream = paced(packs.generate(a.voice, chunk), chunk, RATE)
            if not a.legacy:
                ahead = max(0.0, play_until - time.monotonic()) if first_audio is not None else 0.0
                stream = speech_text.gate(stream, pacer.need_s(a.voice, chunk, ahead), RATE)
            for pcm in stream:
                now = time.monotonic()
                if first_audio is None:
                    first_audio, play_until = now, now
                elif now > play_until:
                    gap = now - play_until
                    gaps += gap
                    gap_n += gap > 0.15
                    mid_gaps[0] += gap if mine else 0.0   # inside a sentence (the worst kind)
                    heard.append(np.zeros(int(gap * RATE), np.float32))
                    play_until = now
                play_until += pcm.size / RATE
                heard.append(pcm)
                mine.append(pcm)
                speech_s += np.count_nonzero(pcm) / RATE   # the pauses Juno adds are exact zeros
            tts_s += time.monotonic() - ts
            spoken.append(chunk)
            pacer.observe(a.voice, time.monotonic() - ts, sum(np.count_nonzero(x) for x in mine) / RATE, len(chunk))
            sent = np.concatenate(mine) if mine else np.zeros(0, np.float32)
            if np.count_nonzero(sent) > RATE:   # a sentence of 1 s or more: its own pitch
                chunk_f0.append(median_f0(sent, RATE))

        stream_ = ([type("R", (), {"text": w + " "}) for w in a.text.split()] if a.text
                   else stream_generate(lm, tok, ids, max_tokens=a.max_tokens, sampler=sampler))
        for resp in stream_:
            if tok1 is None:
                tok1 = time.monotonic() - t0
            buf += resp.text
            while True:
                chunk, buf = pop_sentence(buf, first=not spoken)
                if chunk is None:
                    break
                speak(chunk)
        if buf.strip():
            speak(buf)
        audio = np.concatenate(heard) if heard else np.zeros(0, np.float32)
        f0 = median_f0(audio, RATE)
        f0s.append(f0)
        row = dict(reply=i + 1, talker_first_token=round(tok1 or 0, 2),
                   first_audio_after_talker_start=round((first_audio or t0) - t0, 2),
                   first_audio_after_first_token=round((first_audio or t0) - t0 - (tok1 or 0), 2),
                   speech_rtf=round(tts_s / max(speech_s, 1e-6), 2), audio_s=round(audio.size / RATE, 1),
                   gaps_s=round(gaps, 2), gaps_over_150ms=gap_n, chunks=chunks, median_f0=round(f0, 1),
                   text=" ".join(spoken)[:160])
        rows.append(row)
        print(json.dumps(row), flush=True)
        if a.wav_dir:
            Path(a.wav_dir).mkdir(parents=True, exist_ok=True)
            tag = ("legacy-" if a.legacy else "") + a.voice.replace(":", "-")
            write_wav(Path(a.wav_dir) / (f"{tag}--same-reply.wav" if a.text else f"{tag}--reply{i + 1}.wav"), audio)
    # Sentence to sentence: the 10th to 90th percentile of each sentence's median pitch, in semitones.
    good = [f for f in chunk_f0 if f > 0]
    spread = semitones(float(np.percentile(good, 90)), float(np.percentile(good, 10))) if len(good) > 2 else 0.0
    first = sorted(r["first_audio_after_talker_start"] for r in rows)[len(rows) // 2]
    first_tok = sorted(r["first_audio_after_first_token"] for r in rows)[len(rows) // 2]
    summary = dict(voice=a.voice, legacy=a.legacy, sentence_pitch_spread_semitones=round(spread, 2),
                   sentences=len(good),
                   median_first_audio_s=first, median_first_audio_after_first_token_s=first_tok,
                   total_gaps_s=round(sum(r["gaps_s"] for r in rows), 2), gaps_inside_sentences_s=round(mid_gaps[0], 2),
                   gaps_over_150ms=sum(r["gaps_over_150ms"] for r in rows),
                   median_speech_rtf=sorted(r["speech_rtf"] for r in rows)[len(rows) // 2])
    print("SUMMARY " + json.dumps(summary), flush=True)
    if a.json:
        Path(a.json).write_text(json.dumps({"summary": summary, "replies": rows}, indent=1))
    # The app keeps the system prompt in a KV cache (first token ~0.1-0.2 s); this test reads it every time
    # (~0.4-0.5 s), so the start target is checked from the talker's first token.
    ok = spread <= 3.0 and first_tok <= 1.2
    print("PASS" if ok else "FAIL (target: sentence pitch spread <= 3 semitones, median first audio <= 1.2 s "
          "after the talker's first token)")
    return 0 if ok else 1


def legacy_paced(segments, chunk, rate):
    """speech_text.paced as it was in v0.9.1 (each streamed piece trimmed, a full-stop pause after it)."""
    from speech_text import pause_after, silence, trim_silence
    prev = None
    for pcm in segments:
        if prev is not None:
            yield np.concatenate([prev, silence(pause_after("."), rate)])
        prev = trim_silence(pcm, rate, lead=True, tail=True)
    if prev is not None:
        yield np.concatenate([prev, silence(pause_after(chunk), rate)])


if __name__ == "__main__":
    sys.exit(main())
