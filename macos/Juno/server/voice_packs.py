"""Voice packs: other on-device TTS engines next to Kokoro (all through mlx-audio).

    melo:EN-US / melo:EN-BR / melo:EN_INDIA / melo:EN-AU   MeloTTS English (44.1 kHz)
    soprano                                               Soprano 1.1 80M (32 kHz, one voice)
    clone:<name>                                          MOSS-TTS-Nano with a reference clip (48 kHz)
    mac:<voice identifier>                                macOS Premium / Enhanced voices through the bundled juno-say
                                                          helper (AVSpeechSynthesizer): no GPU, no download

Clone voices are made in the app from a 10-30 s clip the owner has the right to use; the clip and its
consent record live in Juno's support folder (voices/<name>.wav + .json) and never leave the Mac.
Each pack loads when one of its voices is chosen; only one pack is kept loaded. Output is resampled
to the engine's 24 kHz so the rest of the pipeline is unchanged.
"""
from __future__ import annotations

import json
import re
from math import gcd
from pathlib import Path
from typing import Iterator

import numpy as np

OUT_RATE = 24000
PACKS = {
    "melo": ("mlx-community/MeloTTS-English-MLX", 44100),
    "soprano": ("mlx-community/Soprano-1.1-80M-bf16", 32000),
    "clone": ("mlx-community/MOSS-TTS-Nano-100M", 48000),
    # Ming 3.0 TTS 0.5B (MIT), 8-bit MLX; downloaded to Juno's own model folder, rate-limited.
    "ming": (str(Path.home() / ".cache/juno-voice-models/mlx-community/Ming-3.0-tts-0.5B-8bit"), 44100),
}
MING_VOICES = ("US_Emma", "US_James", "UK_Charlotte", "UK_George", "US_Stella")
PACKS["breeze"] = (str(Path.home() / ".cache/juno-voice-models/mlx-community/Breeze-TTS-2-mlx-4bit"), 24000)
# The voices Juno offers (owner, 8 Dec 2026). The other packs' code stays but is not offered or loaded.
OFFERED = {"breeze", "ming"}
# Memory a pack needs on top of the brain (GB, measured 7-8 Dec), for the fallback to Kokoro.
PACK_GB = {"breeze": 3.5, "ming": 2.0}


def _reseed() -> None:
    import os
    import mlx.core as mx
    mx.random.seed(int.from_bytes(os.urandom(4), "little"))


def swap_used_gb() -> float:
    """Swap in use (sysctl vm.swapusage), for the per-turn timing line: a full swap is why a first reply
    after idle can crawl (1.4 tokens/s and 4.6 s of speech recognition on 8 Dec 2026)."""
    import subprocess
    try:
        out = subprocess.run(["sysctl", "-n", "vm.swapusage"], capture_output=True, text=True, timeout=2).stdout
        return float(re.search(r"used = ([\d.]+)M", out).group(1)) / 1024
    except Exception:
        return -1.0


def available_gb() -> float:
    """Free + inactive + speculative memory from vm_stat (what can be used without swapping much)."""
    import subprocess
    try:
        out = subprocess.run(["vm_stat"], capture_output=True, text=True, timeout=2).stdout
        page = int(re.search(r"page size of (\d+)", out).group(1))
        pages = sum(int(re.search(rf"{k}:\s+(\d+)", out).group(1)) for k in ("Pages free", "Pages inactive", "Pages speculative"))
        return pages * page / 1e9
    except Exception:
        return 99.0


# Breeze TTS 2 designs a voice from a description (research / non-commercial weights: personal use only).
BREEZE_VOICES = {
    "female": "A warm, clear young woman speaking naturally, friendly and calm.",
    "male": "A warm, clear man in his thirties speaking naturally, friendly and calm.",
}
# v0.9.2: one fixed voice per Breeze speaker. Designing the voice from the description on every sentence
# gave a different woman each time (median pitch moved 8.8 semitones between sentences, 8 Dec 2026).
# Now a reference clip, designed once (description above, cfg 4, seed below) and shipped in
# Resources/voices, is cloned for every sentence with a fixed seed, and its prompt prefix is
# computed once and reused.
BREEZE_REF_TEXT = ("Hi, I'm Juno. I keep track of your day, your notes and your reminders, "
                   "and I'm happy to help with whatever comes next.")
BREEZE_REF_SEED = {"female": 11, "male": 23}
BREEZE_SEED = 7            # every sentence samples from the same seed
# v0.12.2: Breeze's frame loop without a GPU round trip per frame (JUNO_BREEZE_PIPELINE=0: the stock loop).
BREEZE_PIPELINE = __import__("os").environ.get("JUNO_BREEZE_PIPELINE", "1") != "0"
BREEZE_TEMP = 0.7          # 0.9 (the default) sometimes ran on past the text (a 60 s "sentence" in testing)
_HERE = Path(__file__).resolve().parent.parent
VOICE_DIRS = (_HERE / "voices", _HERE / "Resources" / "voices")   # app bundle, then the repo
MELO_SPEAKERS = ("EN-US", "EN-BR", "EN_INDIA", "EN-AU")
# The talk-speed setting works by changing the speaking rate where the engine supports it.
SPEED_OK = {"melo", "mac"}
# macOS voices are not MLX models: a small helper process speaks them (Resources/juno-say).
JUNO_SAY = Path(__file__).resolve().parent.parent / "juno-say"


def pack_of(voice: str) -> str | None:
    p = (voice or "").split(":", 1)[0]
    return p if p in PACKS or (p == "mac" and ":" in (voice or "")) else None


def _resample(a: np.ndarray, sr: int) -> np.ndarray:
    if sr == OUT_RATE or a.size == 0:
        return a.astype(np.float32)
    from scipy.signal import resample_poly
    g = gcd(int(sr), OUT_RATE)
    return resample_poly(a, OUT_RATE // g, int(sr) // g).astype(np.float32)


class PackVoices:
    def __init__(self, support_dir: Path, emit=print):
        self.dir = support_dir / "voices"
        self.emit = emit
        self.models: dict[str, object] = {}
        self.fallbacks = 0   # sentences spoken in the fallback voice since the last turn's timing line
        self.last: dict = {}   # the engine and speaker that made the last sentence (v0.10.1)
        self.interval = 0.5    # Breeze streams this many seconds of audio per piece (the reply's first clause: less)

    def fallback_note(self) -> str:
        n, self.fallbacks = self.fallbacks, 0
        return f" fallback_sentences={n}" if n else ""

    # ---- which voices exist ----
    def clone_names(self) -> list[str]:
        out = []
        for j in sorted(self.dir.glob("*.json")) if self.dir.exists() else []:
            try:
                meta = json.loads(j.read_text())
            except ValueError:
                continue
            if meta.get("consent") and j.with_suffix(".wav").exists():
                out.append(j.stem)
        return out

    def valid(self, voice: str) -> bool:
        p = pack_of(voice)
        if p not in OFFERED:   # v0.8: Breeze and Ming only (the older packs' models may be gone)
            return False
        arg = voice.split(":", 1)[1] if ":" in voice else ""
        if p == "melo":
            return arg in MELO_SPEAKERS
        if p == "soprano":
            return True
        if p == "ming":
            return arg in MING_VOICES and Path(PACKS["ming"][0], "config.json").exists()
        if p == "breeze":
            return arg in BREEZE_VOICES and Path(PACKS["breeze"][0], "config.json").exists()
        if p == "mac":
            return bool(re.fullmatch(r"com\.apple\.[\w.-]{3,120}", arg)) and JUNO_SAY.exists()
        return bool(re.fullmatch(r"[\w .-]{1,40}", arg)) and arg in self.clone_names()

    # ---- loading (GPU thread) ----
    def ensure(self, voice: str) -> None:
        p = pack_of(voice)
        if p is None or p in self.models:
            return
        if p == "mac":
            # A helper process, not a model: no GPU memory to free for it, and MLX packs can stay loaded.
            import subprocess
            self.models["mac"] = subprocess.Popen([str(JUNO_SAY), "--serve"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
            # Warm the voice once (about 1 s cold), so the first reply starts at once.
            for _ in self._mac(self.models["mac"], voice.split(":", 1)[1], "Hi.", 1.0):
                pass
            self.emit("MEMORY", "voice pack mac (system voices) ready")
            return
        import gc
        import time
        import mlx.core as mx
        from mlx_audio.tts.utils import load_model
        for other in list(self.models):   # one pack at a time
            self._drop(other)
        gc.collect()
        mx.clear_cache()
        t = time.time()
        self.models[p] = load_model(PACKS[p][0])
        if p == "breeze":
            self._breeze_prefix = {}
        if p in ("ming", "breeze"):   # the first generation compiles kernels (~1 s more): do it now, not in the first reply
            for _ in self.generate(voice, "Hi."):
                pass
        self.emit("MEMORY", f"voice pack {p} loaded in {time.time() - t:.1f}s, active={mx.get_active_memory() / 1e9:.2f}GB")

    def unload(self) -> None:
        import gc
        import mlx.core as mx
        for other in list(self.models):
            self._drop(other)
        gc.collect()
        mx.clear_cache()

    @staticmethod
    def _moss_tokenizer() -> str:
        """The MLX copy of MOSS's audio tokenizer in the local cache (its config names the upstream repo)."""
        from huggingface_hub import snapshot_download
        return snapshot_download("mlx-community/MOSS-Audio-Tokenizer-Nano", local_files_only=True)

    # ---- speech ----
    def generate(self, voice: str, text: str, speed: float = 1.0) -> Iterator[np.ndarray]:
        """Float32 audio at 24 kHz for one sentence."""
        self.ensure(voice)
        p = pack_of(voice)
        m = self.models[p]
        arg = voice.split(":", 1)[1] if ":" in voice else ""
        mod = type(m).__module__.split(".")   # mlx_audio.tts.models.<family>...: the model that really ran
        self.last = {"voice": voice, "pack": p, "speaker": arg,
                     "engine": mod[mod.index("models") + 1] if "models" in mod[:-1] else type(m).__name__}
        if p == "mac":
            yield from self._mac(m, arg, text, speed)
            return
        if p == "melo":
            it = m.generate(text, voice=arg, speed=speed)
        elif p == "soprano":
            it = m.generate(text)
        elif p == "breeze":
            yield from self._breeze(m, arg, text)
            return
        elif p == "ming":
            # Streams half-second chunks: speech starts in about 2 s next to the talker (measured 7 Dec).
            it = m.generate(text=text, voice=arg, stream=True, streaming_interval=0.5)
        else:
            it = m.generate(text, ref_audio=str(self.dir / f"{arg}.wav"), audio_tokenizer_source=self._moss_tokenizer())
        for r in it:
            sr = int(getattr(r, "sample_rate", 0) or PACKS[p][1])
            yield _resample(np.array(r.audio, dtype=np.float32).reshape(-1), sr)

    # ---- Breeze with one fixed voice ----
    def breeze_ref(self, arg: str) -> Path:
        """The reference clip for a Breeze voice: shipped with the app, or designed once and saved here."""
        name = f"breeze-{arg}.wav"
        for d in VOICE_DIRS:
            if (d / name).exists():
                return d / name
        out = self.dir / name
        if not out.exists():
            import mlx.core as mx
            m = self.models["breeze"]
            parts = [np.array(r.audio, dtype=np.float32).reshape(-1) for r in m.generate(
                text=BREEZE_REF_TEXT, voice="S0", instruct=BREEZE_VOICES[arg], cfg_scale=4.0,
                seed=BREEZE_REF_SEED.get(arg, 11), temperature=BREEZE_TEMP)]
            _reseed()
            import wave
            out.parent.mkdir(parents=True, exist_ok=True)
            with wave.open(str(out), "wb") as w:
                w.setnchannels(1)
                w.setsampwidth(2)
                w.setframerate(OUT_RATE)
                w.writeframes((np.clip(np.concatenate(parts), -1, 1) * 32767).astype("<i2").tobytes())
            self.emit("STATUS", f"Breeze {arg} voice designed once and saved ({out.name})")
        return out

    def _breeze_cache(self, m, arg: str):
        """Backbone state after [reference text, reference audio]: the same for every sentence."""
        import mlx.core as mx
        if arg not in self._breeze_prefix:
            ref = self.breeze_ref(arg)
            spk = m._speaker("S0")
            ref_text = m.text_encoder_proj(m.text_encoder(m._text_ids(f"{spk}{BREEZE_REF_TEXT}")[None, :]))
            codes = m._encode_reference(str(ref))
            eos = mx.full((1, 1, m.num_codebooks), m.config.codebook_eos_token_id)
            emb = mx.concatenate([ref_text, m.backbone_model.embed_tokens(codes), m.backbone_model.embed_tokens(eos)], axis=1)
            cache = m.backbone_model.make_cache()
            m.backbone_model(input_embeddings=emb, cache=cache)
            mx.eval([c.keys for c in cache] + [c.values for c in cache])
            self._breeze_prefix[arg] = cache
        return self._breeze_prefix[arg]

    def _breeze(self, m, arg: str, text: str) -> Iterator[np.ndarray]:
        """One sentence in the fixed voice: Breeze's own generate loop, with its prompt reduced to the new
        text and its cache starting from the reference prefix. The seed is fixed for the sentence; after it
        the generator is reseeded from the OS, so the talker's sampling stays random."""
        import mlx.core as mx
        from mlx_lm.models.cache import KVCache
        prefix = self._breeze_cache(m, arg)
        bb = m.backbone_model

        def make_cache():
            out = []
            for c in prefix:
                k = KVCache()
                k.keys, k.values, k.offset = c.keys[..., :c.offset, :], c.values[..., :c.offset, :], c.offset
                out.append(k)
            return out

        def target_only(text_, *, voice, instruct, ref_audio, ref_text):
            ids = m._text_ids(f"{m._speaker(voice)}{text_}")
            return m.text_encoder_proj(m.text_encoder(ids[None, :]))

        mx.random.seed(BREEZE_SEED)
        # ~13 frames a second of speech and ~15 characters a second: allow 2.5x the expected length.
        cap = int(40 + 2.2 * len(text))
        if BREEZE_PIPELINE and "\n" not in text and len(text.strip()) <= 600:
            try:
                yield from self._breeze_pipelined(m, make_cache, target_only(text.strip(), voice="S0", instruct=None,
                                                                           ref_audio=None, ref_text=None), cap)
            finally:
                _reseed()
            return
        bb.make_cache, m._prompt_embeddings = make_cache, target_only
        try:
            for r in m.generate(text=text, voice="S0", temperature=BREEZE_TEMP, max_tokens=cap,
                                stream=True, streaming_interval=self.interval):
                yield np.array(r.audio, dtype=np.float32).reshape(-1)
        finally:
            del bb.make_cache, m._prompt_embeddings   # back to the class methods
            _reseed()

    def _breeze_pipelined(self, m, make_cache, cond, cap: int) -> Iterator[np.ndarray]:
        """v0.12.2: Breeze's frame loop (mlx_audio's generate, with no guidance and no repetition penalty, as Juno
        always calls it) without waiting for the GPU on every frame. The stock loop reads each frame's first code
        back to the CPU before it builds the rest of the frame, then reads the frame back again before the next
        backbone step, so the GPU sits idle while Python builds every step. Here a frame stays on the GPU: the
        next backbone step is queued straight after it, and the codes are read one frame late (the end-of-speech
        code too, so one spare frame is computed and dropped). The random draws happen in the same order, so the
        codes and the audio are the same as the stock loop's for the same seed (tools/breeze_pipeline_test.py)."""
        import mlx.core as mx
        bb, depth = m.backbone_model, m.depth_decoder
        nc, eos_id = m.num_codebooks, m.vocab_size
        rate = getattr(m.audio_tokenizer, "decode_upsample_rate", None) or m.audio_tokenizer.decoder.decode_upsample_rate
        chunk_frames = max(1, int(self.interval * m.sample_rate / rate))
        dec = m.audio_tokenizer.decoder
        kw = dict(temperature=BREEZE_TEMP, top_p=1.0, top_k=50)

        def frame_of(h):
            first = m._sample_array(m._mask_reserved_codec_logits(m.lm_head(h)), allow_eos=True, **kw).reshape(1)
            cache = depth.model.make_cache()
            depth.start_frame(h, cache)
            toks, tok = [first], first
            for i in range(nc - 1):
                lg = m._mask_reserved_codec_logits(depth.step_logits(cache, head_idx=i, token_id=tok))
                tok = m._sample_array(lg, **kw).reshape(1)
                toks.append(tok)
            return mx.concatenate(toks).astype(mx.int32)

        def audio(frames):
            codes = mx.array(frames, dtype=mx.int32)[None, :, :]
            a = m._audio_vector(dec.streaming_step(mx.transpose(codes, (0, 2, 1))))
            mx.eval(a)
            return np.array(a, dtype=np.float32).reshape(-1)

        cache = make_cache()
        h = bb(input_embeddings=cond, cache=cache)[:, -1, :]
        dec.reset_streaming_state()
        pending: list[list[int]] = []
        prev, made = None, 0
        try:
            while True:
                cur = None
                if made < cap:   # the stock loop's max_tokens
                    cur = frame_of(h)
                    made += 1
                    h = bb(input_ids=cur[None, None, :], cache=cache)[:, -1, :]
                    mx.async_eval(cur, h)
                if prev is not None:
                    codes = prev.tolist()
                    if codes[0] == eos_id:
                        break
                    pending.append(codes)
                    if len(pending) >= chunk_frames:
                        yield audio(pending[:chunk_frames])
                        del pending[:chunk_frames]
                if cur is None:
                    break
                prev = cur
            if pending:
                yield audio(pending)
        finally:
            dec.reset_streaming_state()

    def _drop(self, name: str) -> None:
        m = self.models.pop(name, None)
        if hasattr(m, "terminate"):   # the juno-say helper
            m.terminate()

    def _mac(self, proc, voice_id: str, text: str, speed: float) -> Iterator[np.ndarray]:
        """Stream one sentence from juno-say: 4-byte length + float32 PCM at 24 kHz, zero length to end."""
        import struct
        if proc.poll() is not None:   # the helper exited: start a new one
            self.models.pop("mac", None)
            self.ensure("mac:" + voice_id)
            proc = self.models["mac"]
        proc.stdin.write((json.dumps({"voice": voice_id, "text": text, "rate": speed}) + "\n").encode())
        proc.stdin.flush()
        while True:
            head = proc.stdout.read(4)
            if len(head) < 4:
                return
            n = struct.unpack("<I", head)[0]
            if n == 0:
                return
            yield np.frombuffer(proc.stdout.read(n), dtype=np.float32).copy()
