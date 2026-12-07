"""Run an mlx-audio speech engine on every input in inputs.json.

    .venv-stt/bin/python run_mlx_engine.py qwen3-asr|granite-5-2b|granite-470m|nemotron-3.5
    .venv-stt/bin/python run_mlx_engine.py cohere-2b|cohere-2b-clean|cohere-nano|cohere-nano-clean
    .venv-stt/bin/python run_mlx_engine.py cohere-2b-8bit|cohere-2b-4bit|cohere-nano-8bit|cohere-nano-4bit

Writes out/<engine>.json (input id -> segments, word timings when the engine
gives them, processing seconds, peak memory) and the model load time, and prints one line per track to progress.log for the heartbeat. Inputs already
done are skipped, so a killed run resumes.
"""

import json
import os
import sys
import time
from pathlib import Path

import mlx.core as mx
import numpy as np
import soundfile
from mlx_audio.stt import load

HERE = Path(__file__).parent
RUN = Path(os.environ.get("ENGINE_RUN", "~/Library/Caches/pipit-bench/engines")).expanduser()
VERBATIM = ("Audio transcription. Language: as spoken. Wording: verbatim, including fillers and "
            "repetitions. Formatting: punctuation and capitalization. Output: transcript only.")
ENGINES = {
    "qwen3-asr": {"model": "mlx-community/Qwen3-ASR-1.7B-8bit", "chunk": None,
                  "kwargs": {"language": "English", "max_tokens": 65536}},
    "granite-5-2b": {"model": "ibm-granite/granite-speech-5.0-2b", "chunk": 90.0,
                     "kwargs": {"language": None, "punctuate": True, "max_tokens": 2048}},
    "granite-470m": {"model": "ibm-granite/granite-speech-5.0-470m-turboctc", "chunk": 90.0, "kwargs": {}},
    "nemotron-3.5": {"model": "nvidia/NVIDIA-Nemotron-3.5-Transcribe-30B-A4B-NVFP4", "chunk": None,
                     "kwargs": {"task": "asr", "prompt": VERBATIM, "word_timestamps": True,
                                "max_tokens": 65536}},
    # Cohere Transcribe 2 cuts its own 35 s windows at quiet points and times
    # words with its own heads. "verbatim" keeps fillers and repetitions,
    # "clean" drops them.
    "cohere-2b": {"model": "CohereLabs/cohere-transcribe-2.0", "chunk": None,
                  "kwargs": {"language": "en", "transcript_mode": "verbatim", "word_timestamps": True}},
    "cohere-2b-clean": {"model": "CohereLabs/cohere-transcribe-2.0", "chunk": None,
                        "kwargs": {"language": "en", "transcript_mode": "clean", "word_timestamps": True}},
    "cohere-nano": {"model": "CohereLabs/cohere-transcribe-2.0-nano", "chunk": None,
                    "kwargs": {"language": "en", "transcript_mode": "verbatim", "word_timestamps": True}},
    "cohere-nano-clean": {"model": "CohereLabs/cohere-transcribe-2.0-nano", "chunk": None,
                          "kwargs": {"language": "en", "transcript_mode": "clean", "word_timestamps": True}},
}
# Quantized copies, made in the run folder with
#   python -m mlx_audio.convert --hf-path CohereLabs/<model> --mlx-path models/<model>-<bits>bit \
#       --model-domain stt --dtype bfloat16 --quantize --q-bits <bits>
# The word timing heads stay in float32.
for _bits in (8, 4):
    for _name, _model in (("cohere-2b", "cohere-transcribe-2.0"), ("cohere-nano", "cohere-transcribe-2.0-nano")):
        ENGINES[f"{_name}-{_bits}bit"] = {**ENGINES[_name], "model": str(RUN / "models" / f"{_model}-{_bits}bit")}
# The same models through cohere_batched.py: every window of a track decoded at
# once, with the loop guard.
for _name in [n for n in ENGINES if n.startswith("cohere-")]:
    ENGINES[f"{_name}-batched"] = {**ENGINES[_name], "batched": True}
RATE = 16000


def segments_of(result, offset: float, seconds: float) -> list[dict]:
    found = []
    for s in getattr(result, "segments", None) or []:
        text = s.get("text", "") if isinstance(s, dict) else getattr(s, "text", "")
        start = s.get("start", 0.0) if isinstance(s, dict) else getattr(s, "start", 0.0)
        end = s.get("end", start) if isinstance(s, dict) else getattr(s, "end", start)
        if text and text.strip():
            found.append({"start": float(start) + offset, "end": float(end) + offset, "text": text})
    if not found and (result.text or "").strip():
        found.append({"start": offset, "end": offset + seconds, "text": result.text})
    return found


def words_of(result) -> list[dict]:
    """Word timings from segments that carry them, in recording seconds."""
    return [{"start": float(w["start"]), "end": float(w["end"]), "text": w["word"]}
            for s in getattr(result, "segments", None) or [] if isinstance(s, dict)
            for w in s.get("words") or []]


def chunks(audio: np.ndarray, seconds: float) -> list[tuple[np.ndarray, float]]:
    """Cut at the quietest 100 ms within the last 15 s of each piece."""
    pieces, at, size = [], 0, int(seconds * RATE)
    while at < len(audio):
        end = min(len(audio), at + size)
        if end < len(audio):
            window = audio[end - 15 * RATE: end]
            frames = len(window) // 1600
            energy = np.mean(window[: frames * 1600].reshape(frames, 1600) ** 2, axis=1)
            end = end - 15 * RATE + int(np.argmin(energy)) * 1600 + 800
        pieces.append((audio[at:end], at / RATE))
        at = end
    return pieces


def main() -> None:
    name = sys.argv[1]
    spec = ENGINES[name]
    out_path = RUN / "out" / (f"{name}.json")
    out_path.parent.mkdir(exist_ok=True)
    done = json.loads(out_path.read_text()) if out_path.exists() else {}
    log = open(RUN / "progress.log", "a")
    started = time.monotonic()
    model = load(spec["model"])
    load_seconds = time.monotonic() - started
    for item in json.loads((RUN / "inputs.json").read_text()):
        if item["id"] in done:
            continue
        mx.reset_peak_memory()
        started = time.monotonic()
        audio, rate = soundfile.read(item["wav"], dtype="float32")
        assert rate == RATE
        segments, words = [], []
        if spec["chunk"]:
            for piece, offset in chunks(audio, spec["chunk"]):
                result = model.generate(mx.array(piece), **spec["kwargs"])
                segments += segments_of(result, offset, len(piece) / RATE)
        elif spec.get("batched"):
            from types import SimpleNamespace

            from cohere_batched import transcribe

            found = transcribe(model, item["wav"], transcript_mode=spec["kwargs"]["transcript_mode"])
            result = SimpleNamespace(segments=found, text=" ".join(s["text"] for s in found))
            segments = segments_of(result, 0.0, item["seconds"])
            words = words_of(result)
        else:
            result = model.generate(item["wav"], **spec["kwargs"])
            segments = segments_of(result, 0.0, item["seconds"])
            words = words_of(result)
        elapsed = time.monotonic() - started
        peak = mx.get_peak_memory() / 2**30
        done[item["id"]] = {"segments": segments, "processingSeconds": elapsed, "peakGB": round(peak, 2),
                            "loadSeconds": round(load_seconds, 2)}
        if words:
            done[item["id"]]["words"] = words
        out_path.write_text(json.dumps(done))
        line = "DONE %s %s %d segments %.0f s peak %.1f GB" % (name, item["id"], len(segments), elapsed, peak)
        print(line, flush=True)
        log.write(line + "\n")
        log.flush()
    del model
    log.write(f"ENGINE-END {name}\n")
    log.flush()


if __name__ == "__main__":
    main()
