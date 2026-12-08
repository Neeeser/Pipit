"""Warm speed of a Cohere Transcribe 2 model on mlx-audio over every input track.

    .venv-stt/bin/python measure_speed.py <model id or folder> verbatim|clean [batched]

Loads the model once, transcribes 30 s of one track to warm it up, then times
every track in inputs.json in the same process, the way `pipit-eval asr` times
a batch. Prints one line: load time, transcription time and speed, the whole
process time including load and warm-up, and peak memory. `batched` decodes
through cohere_batched.py instead of mlx-audio's own generate.
"""

import json
import os
import sys
import time
from pathlib import Path

import mlx.core as mx
import soundfile
from mlx_audio.stt import load

from cohere_batched import transcribe

RUN = Path(os.environ.get("ENGINE_RUN", "~/Library/Caches/pipit-bench/engines")).expanduser()


def main() -> None:
    model_id, mode = sys.argv[1], sys.argv[2]
    batched = len(sys.argv) > 3 and sys.argv[3] == "batched"
    items = json.loads((RUN / "inputs.json").read_text())
    started = time.monotonic()
    model = load(model_id)
    load_seconds = time.monotonic() - started

    def run(audio):
        if batched:
            return transcribe(model, audio, transcript_mode=mode)
        return model.generate(audio, language="en", transcript_mode=mode, word_timestamps=True)

    audio, rate = soundfile.read(items[7]["wav"], dtype="float32")
    run(mx.array(audio[: 30 * rate]))
    seconds = processing = 0.0
    for item in items:
        began = time.monotonic()
        run(item["wav"])
        processing += time.monotonic() - began
        seconds += item["seconds"]
    total = time.monotonic() - started
    print(
        "%s %s%s: load %.1fs, transcription %.1fs for %.0f s audio -> warm RTFx %.0f; "
        "whole process incl load+warmup %.1fs -> RTFx %.0f; peak %.1f GB"
        % (
            Path(model_id).name, mode, " batched" if batched else "", load_seconds, processing, seconds,
            seconds / processing, total, seconds / total, mx.get_peak_memory() / 2**30,
        )
    )


if __name__ == "__main__":
    main()
