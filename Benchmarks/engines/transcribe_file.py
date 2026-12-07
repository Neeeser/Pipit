"""Transcribe one audio file with an mlx-audio engine and write its timed words.

    python Benchmarks/engines/transcribe_file.py <engine> <audio> <out.json>

`pipit-eval bench --engine external:<engine>` runs this once per track, so the
whole Pipit pipeline (speaker separation, attribution, assembly) can score a
model that has no Swift port yet. <engine> is a name in run_mlx_engine.ENGINES
whose model reports word timings. The output is a JSON list of words with
start, end and text, in seconds from the start of the file.
"""

import json
import sys
from pathlib import Path

from mlx_audio.stt import load

from run_mlx_engine import ENGINES, words_of


def main() -> None:
    name, audio, out = sys.argv[1], sys.argv[2], Path(sys.argv[3])
    spec = ENGINES[name]
    if spec["chunk"] or not spec["kwargs"].get("word_timestamps"):
        sys.exit(f"{name} does not report word timings for a whole file")
    result = load(spec["model"]).generate(audio, **spec["kwargs"])
    out.write_text(json.dumps(words_of(result)))


if __name__ == "__main__":
    main()
