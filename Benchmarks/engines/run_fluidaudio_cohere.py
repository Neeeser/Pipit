"""Run FluidAudio's own Cohere Transcribe 2 engine on every input, for comparison with Pipit's.

    python3 Benchmarks/engines/run_fluidaudio_cohere.py nano|full

Needs FluidAudio's `fluidaudiocli` built from a checkout and the models from
`FluidInference/cohere-transcribe-2.0-nano-coreml` (q8) or
`FluidInference/cohere-transcribe-2.0-coreml` (f16), under FLUIDAUDIO_DIR
(`src/.build/release/fluidaudiocli`, `models/nano/q8`, `models/full/f16`).
Writes out/fluidaudio-cohere-2-<model>.json in the same shape as the other
runners. `processingSeconds` is the tool's own transcription time, model load
excluded; `wallSeconds` is the whole process, load and compile included.
"""

import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

RUN = Path(os.environ.get("ENGINE_RUN", "~/Library/Caches/pipit-bench/engines")).expanduser()
FLUID = Path(os.environ.get("FLUIDAUDIO_DIR", "~/Library/Caches/pipit-bench/fluidaudio-0.18.7")).expanduser()
MODELS = {"nano": ("2.0-nano", FLUID / "models/nano/q8"), "full": ("2.0", FLUID / "models/full/f16")}
WORD = re.compile(r"^\[\s*([\d.]+)\s*-\s*([\d.]+)\]\s(.*)$")
TOTAL = re.compile(r"Total time:\s+([\d.]+)s")

model = sys.argv[1]
name, model_dir = MODELS[model]
out_path = RUN / "out" / f"fluidaudio-cohere-2-{model}.json"
done = json.loads(out_path.read_text()) if out_path.exists() else {}
for item in json.loads((RUN / "inputs.json").read_text()):
    if item["id"] in done:
        continue
    started = time.monotonic()
    run = subprocess.run([str(FLUID / "src/.build/release/fluidaudiocli"), "cohere-transcribe", item["wav"],
                          "--model-dir", str(model_dir), "--model", name, "--language", "en", "--timestamps"],
                         check=True, capture_output=True, text=True)
    wall = time.monotonic() - started
    segments = [{"start": float(m[1]), "end": float(m[2]), "text": m[3]}
                for m in map(WORD.match, run.stdout.splitlines()) if m]
    total = TOTAL.search(run.stderr)
    capped = "hit the decode cap" in run.stderr
    done[item["id"]] = {"segments": segments, "processingSeconds": float(total[1]) if total else wall,
                        "wallSeconds": wall, "cappedWindows": capped}
    out_path.write_text(json.dumps(done))
    print("%s %s: %d words, %.1f s (%.1f s wall)%s" % (model, item["id"], len(segments),
          done[item["id"]]["processingSeconds"], wall, ", DECODE CAP HIT" if capped else ""), flush=True)
