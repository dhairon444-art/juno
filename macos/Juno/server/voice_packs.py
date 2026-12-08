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
        if p == "mac":
            yield from self._mac(m, arg, text, speed)
            return
        if p == "melo":
            it = m.generate(text, voice=arg, speed=speed)
        elif p == "soprano":
            it = m.generate(text)
        elif p == "breeze":
            it = m.generate(text=text, voice="S0", instruct=BREEZE_VOICES[arg], stream=True, streaming_interval=0.5)
        elif p == "ming":
            # Streams half-second chunks: speech starts in about 2 s next to the talker (measured 7 Dec).
            it = m.generate(text=text, voice=arg, stream=True, streaming_interval=0.5)
        else:
            it = m.generate(text, ref_audio=str(self.dir / f"{arg}.wav"), audio_tokenizer_source=self._moss_tokenizer())
        for r in it:
            sr = int(getattr(r, "sample_rate", 0) or PACKS[p][1])
            yield _resample(np.array(r.audio, dtype=np.float32).reshape(-1), sr)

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
