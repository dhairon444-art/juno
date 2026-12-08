"""Small audio measures for the voice tests (numpy only, no GPU).

median_f0: the speaker's typical pitch in Hz (autocorrelation per 40 ms frame, voiced frames only).
A different "person" between sentences shows up as a jump of a few semitones in this number.
"""
from __future__ import annotations

import wave
from pathlib import Path

import numpy as np


def frame_f0(a: np.ndarray, rate: int, fmin: float = 70.0, fmax: float = 400.0, frame_s: float = 0.04) -> np.ndarray:
    n = int(rate * frame_s)
    lo, hi = int(rate / fmax), int(rate / fmin)
    rms_all = np.sqrt(np.mean(a ** 2)) if a.size else 0.0
    out = []
    for s in range(0, a.size - n, n // 2):
        x = a[s:s + n].astype(np.float64)
        if np.sqrt(np.mean(x ** 2)) < 0.5 * rms_all:
            continue
        x = x - x.mean()
        c = np.correlate(x, x, "full")[n - 1:]
        if c[0] <= 0:
            continue
        c = c / c[0]
        lag = lo + int(np.argmax(c[lo:hi]))
        if c[lag] > 0.5:   # clearly voiced
            out.append(rate / lag)
    return np.array(out)


def median_f0(a: np.ndarray, rate: int) -> float:
    f = frame_f0(a, rate)
    return float(np.median(f)) if f.size else 0.0


def semitones(a: float, b: float) -> float:
    return float(12 * np.log2(max(a, b) / max(min(a, b), 1e-6)))


def write_wav(path: Path, pcm: np.ndarray, rate: int = 24000) -> None:
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes((np.clip(pcm, -1, 1) * 32767).astype("<i2").tobytes())
