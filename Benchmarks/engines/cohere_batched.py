"""Cohere Transcribe 2 on mlx-audio, decoding all of a recording's windows at once.

mlx-audio 0.6.10 decodes one 35 s window after another and reads every token
back to the CPU before choosing the next, which leaves the GPU mostly idle on a
small decoder. This cuts the recording at the same quiet points, runs the
encoder over a batch of windows, and decodes the batch together, checking for
the end token every few steps. Word timings come from the model's own heads,
as in mlx-audio.

A window whose text repeats one 8-word run three or more times has fallen into
a decoding loop. With `loop_guard`, that window is cut in two at its quietest
point near the middle and each half is decoded again, which moves the context
the loop came from.
"""

from collections import Counter

import mlx.core as mx
import numpy as np
from mlx_audio.stt.models.cohere_asr_v2.alignment import WordAligner

RATE = 16000
WINDOW, SEARCH, FRAME = 35 * RATE, 5 * RATE, 1600


def _quietest(waveform: mx.array, start: int, end: int) -> int:
    candidates = range(start, end - FRAME, FRAME)
    return min(candidates, key=lambda i: float(mx.mean(waveform[i:i + FRAME] ** 2).item()))


def windows(waveform: mx.array) -> list[tuple[int, int]]:
    """The same cut points as mlx-audio: 35 s, moved back to the quietest 100 ms of the last 5 s."""
    spans, position = [], 0
    while position < len(waveform):
        end = min(position + WINDOW, len(waveform))
        if end < len(waveform):
            end = _quietest(waveform, end - SEARCH, end)
        spans.append((position, end))
        position = end
    return spans


def loops(text: str) -> bool:
    words = text.lower().split()
    counts = Counter(tuple(words[i:i + 8]) for i in range(len(words) - 7))
    return bool(counts) and max(counts.values()) >= 3


def _decode(model, waveform, spans, prompt, budget, timestamps):
    features, lengths = model._frontend([waveform[s:e] for s, e in spans])
    dtype = model.model["encoder"].subsampler.layers[0].weight.dtype
    features = features.astype(dtype)
    encoded, valid, states = model.encode(features, lengths, timestamps=timestamps)
    memory = model.model["decoder"].proj(encoded)
    count = len(spans)
    cache, ids = model.make_cache(), mx.array([prompt] * count)
    eos = model.config.eos_token_id
    done = mx.zeros((count,), dtype=mx.bool_)
    steps = []
    for step in range(budget):
        logits = model.decode(ids, memory, valid, cache)
        token = mx.where(done, eos, mx.argmax(logits[:, -1], axis=-1))
        done = done | (token == eos)
        steps.append(token)
        ids = token[:, None]
        mx.async_eval(ids, done)
        # Reading `done` waits for the GPU, so it is read only now and then.
        if step % 16 == 15 and bool(mx.all(done).item()):
            break
    tokens = np.array(mx.stack(steps, axis=1)) if steps else np.zeros((count, 0), dtype=np.int64)
    texts = []
    for row in tokens:
        ended = np.nonzero(row == eos)[0]
        row = row[: ended[0]] if len(ended) else row
        texts.append(model._tokenizer.decode(row.tolist(), skip_special_tokens=True).strip())
    results = []
    for i, ((start, end), text) in enumerate(zip(spans, texts)):
        segment = {"start": start / RATE, "end": end / RATE, "text": text}
        if timestamps:
            c = model.config
            length = int(lengths[i].item())
            ctc = model.word_timestamp_head[c.word_timestamp_layer](
                states[c.word_timestamp_layer][i:i + 1].astype(mx.float32))
            boundary = model.word_boundary_head(
                states[c.word_boundary_layer][i:i + 1, : (length + 7) // 8].astype(mx.float32),
                features[i:i + 1, :length].astype(mx.float32))
            segment["words"] = WordAligner(model._tokenizer).align(
                text, "en", np.array(ctc[0]), np.array(boundary[0]), length, start / RATE)
        results.append(segment)
    return results


def transcribe(model, audio, *, transcript_mode="verbatim", word_timestamps=True, batch=32,
               loop_guard=True, max_tokens=1024):
    """Segments (with words when asked) for an English recording, a path or a 16 kHz array."""
    from mlx_audio.stt.utils import load_audio

    waveform = load_audio(str(audio), sr=RATE) if isinstance(audio, str) else mx.array(audio)
    if waveform.size == 0:
        return []
    prompt = model.prompt_tokens("en", transcript_mode)
    budget = min(max_tokens, model.config.decoder_config.get("max_position_embeddings", 4096) - len(prompt))
    spans = windows(waveform)
    segments = []
    for first in range(0, len(spans), batch):
        segments += _decode(model, waveform, spans[first:first + batch], prompt, budget, word_timestamps)
    if loop_guard:
        fixed = []
        for segment in segments:
            start, end = int(segment["start"] * RATE), int(segment["end"] * RATE)
            if loops(segment["text"]) and end - start > 2 * SEARCH:
                middle = (start + end) // 2
                cut = _quietest(waveform, middle - SEARCH // 2, middle + SEARCH // 2)
                fixed += _decode(model, waveform, [(start, cut), (cut, end)], prompt, budget, word_timestamps)
            else:
                fixed.append(segment)
        segments = fixed
    return segments
