"""v0.18: exact trims for the talker's KV cache when some layers use a sliding window (Gemma: RotatingKVCache, 512).

mlx_lm's trim_prompt_cache trims all layers or none, and a RotatingKVCache can't be trimmed once more tokens than its
window went through it, so for Gemma every trim silently did nothing and the talker kept a stale tail in its context.
The full-attention layers can still be trimmed; the sliding layers are small (window x heads x dim), so a copy of just
them at safe points (end of the system prompt, end of each turn's prompt) lets any trim back to such a point be exact.
"""
from __future__ import annotations

MAX_SNAPS = 3


def _copy(x):
    import mlx.core as mx   # imported here: juno_server loads MLX after its first status lines
    if isinstance(x, (list, tuple)):
        return type(x)(_copy(y) for y in x)
    return x + 0 if isinstance(x, mx.array) else x


def rot_layers(cache) -> list[int]:
    return [i for i, c in enumerate(cache) if type(c).__name__ == "RotatingKVCache"]


def can_trim(cache) -> bool:
    return all(hasattr(c, "is_trimmable") and c.is_trimmable() for c in cache)


def snap(cache, tokens: list, snaps: list) -> None:
    """Keep a copy of the sliding-window layers at this point (the cache holds exactly `tokens`)."""
    if not tokens or can_trim(cache):
        return
    import mlx.core as mx
    rot = [(i, _copy(cache[i].state)) for i in rot_layers(cache)]
    mx.eval([a for _, st in rot for a in st if isinstance(a, mx.array)])
    keep = [x for x in snaps if len(x[0]) < len(tokens) and tokens[:len(x[0])] == x[0]]
    snaps[:] = keep[-(MAX_SNAPS - 1):] + [(list(tokens), rot)]


def trim(cache, cached: list, common: int, snaps: list) -> int:
    """Trim `cache` (holding `cached`) back to at most `common` tokens in place. Returns the tokens kept, or -1 when
    it can't be done (the caller starts a fresh cache)."""
    from mlx_lm.models.cache import trim_prompt_cache
    if len(cached) <= common:
        return len(cached)
    if can_trim(cache):
        trim_prompt_cache(cache, len(cached) - common)
        return common
    rot = set(rot_layers(cache))
    if not all(i in rot or (hasattr(c, "is_trimmable") and c.is_trimmable()) for i, c in enumerate(cache)):
        return -1
    for toks, saved in reversed(snaps):
        n = len(toks)
        if n <= common and cached[:n] == toks:
            for i, c in enumerate(cache):
                if i not in rot:
                    c.trim(c.offset - n)
            for i, st in saved:
                cache[i].state = _copy(st)   # a copy: the snapshot stays usable
            return n
    return -1
