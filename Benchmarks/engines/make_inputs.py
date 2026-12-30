"""Build inputs.json: the tracks every engine transcribes, with their references.

AMI calls: the four six-minute meetings, remote track from the `laptop` case
and the local microphone from the `headphones` case (no echo). Synthetic pilot:
the same two tracks plus the in-person room microphone, when they exist.
"""

import json
import os
from pathlib import Path

import soundfile

from call_inputs import check_resume, digest

HERE = Path(__file__).parent
RUN = Path(os.environ.get("ENGINE_RUN", "~/Library/Caches/pipit-bench/engines")).expanduser()
ROOT = HERE.parents[1]
CACHE = Path(os.environ.get("PIPIT_BENCH_AUDIO", "~/Library/Caches/pipit-bench")).expanduser()


def reference(words, keep):
    return [{"start": w["start"], "end": w["end"], "text": w["text"]} for w in words if keep(w)]


def add(items, ident, group, wav, words, case=None, track=None, opposite=None):
    sha = digest(wav)
    if case is not None and case["files"][track]["sha256"] != sha:
        raise ValueError(f"{ident} differs from its recorded hash. Regenerate the call.")
    items.append({"id": ident, "group": group, "wav": str(wav), "seconds": soundfile.info(wav).duration,
                  "reference": words, "sha256": sha})
    if opposite is not None:
        items[-1]["otherChannel"] = opposite


# The "-far-end" case ids and group names predate the rename of that track to
# "remote" and are kept so new runs line up with the recorded results.
items = []
for meeting in ["EN2002a", "EN2002b", "EN2002d", "IS1009a"]:
    truth = json.loads((ROOT / (f"Benchmarks/ground-truth/{meeting}.json")).read_text())
    for variant, track, suffix, group in (("laptop", "remote", "far-end", "ami far end"),
                                           ("headphones", "mic", "mic", "ami local mic")):
        folder = CACHE / "calls" / f"{meeting}-{variant}"
        case = json.loads((folder / "case.json").read_text())
        if (case["case"] != folder.name or case.get("generatorVersion") != 3
                or case.get("windowStart") != truth.get("windowStart")
                or case["windowSeconds"] != truth["windowSeconds"]
                or truth["agentToSpeaker"][case["localAgent"]] != case["localSpeaker"]):
            raise ValueError(f"Regenerate {folder.name} with Benchmarks/calls/generate.py before scoring.")
        local = case["localSpeaker"]
        is_mic = track == "mic"
        add(items, f"{meeting}-{suffix}", group, folder / f"{track}.wav",
            reference(truth["words"], lambda w: (w["speaker"] == local) == is_mic), case, track,
            reference(truth["words"], lambda w: (w["speaker"] == local) != is_mic))

bench = CACHE / "synthetic/bench"
for truth_path in sorted((bench / "ground-truth").glob("*.json")):
    truth = json.loads(truth_path.read_text())
    meeting, local = truth["meeting"], truth["synthetic"]["localSpeaker"]
    add(items, meeting + "-far-end", "synthetic far end", bench / (f"calls/{meeting}-laptop/remote.wav"),
        reference(truth["words"], lambda w: w["speaker"] != local))
    add(items, meeting + "-mic", "synthetic local mic", bench / (f"calls/{meeting}-headphones/mic.wav"),
        reference(truth["words"], lambda w: w["speaker"] == local))
    add(items, meeting + "-room", "synthetic in person", bench / "ground-truth" / truth["source"],
        reference(truth["words"], lambda w: True))

RUN.mkdir(parents=True, exist_ok=True)
check_resume(RUN, items)
(RUN / "inputs.json").write_text(json.dumps(items, indent=1))
print("%d tracks, %.0f minutes" % (len(items), sum(i["seconds"] for i in items) / 60))
