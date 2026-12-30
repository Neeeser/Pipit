"""Word timing accuracy for engines that report a time for each word.

    python3 Benchmarks/engines/score_timing.py

Pipit gives each word to a speaker by when it was said, so a transcriber whose
words are right but whose times drift puts words under the wrong person. For
each track this pairs the engine's words with the reference words that have the
same text, in order (difflib's longest matching runs), and measures how far
apart the paired start times are. Words are compared lowercased with
punctuation removed. Engines are read from out/<engine>.json: a "words" list
when the entry has one, otherwise its segments when every segment is one word.
Prints the median start offset and the share of paired words within 0.25 s and
0.5 s, pooled over every track the engine finished; writes per-track numbers to
timing.json.
"""

import difflib
import json
import os
import re
import statistics
from pathlib import Path

from call_inputs import verify_audio

RUN = Path(os.environ.get("ENGINE_RUN", "~/Library/Caches/pipit-bench/engines")).expanduser()


def token(text: str) -> str:
    return re.sub(r"[^a-z0-9']", "", text.lower().replace("’", "'"))


def timed_words(entry: dict) -> list[dict] | None:
    words = entry.get("words")
    if words is None and all(len(s["text"].split()) <= 1 for s in entry["segments"]):
        words = entry["segments"]
    if not words:
        return None
    return [w for w in sorted(words, key=lambda w: w["start"]) if token(w["text"])]


def offsets(reference: list[dict], hypothesis: list[dict]) -> tuple[list[float], int]:
    ref = [token(w["text"]) for w in reference]
    hyp = [token(w["text"]) for w in hypothesis]
    matcher = difflib.SequenceMatcher(None, ref, hyp, autojunk=False)
    found = []
    for block in matcher.get_matching_blocks():
        for k in range(block.size):
            found.append(abs(hypothesis[block.b + k]["start"] - reference[block.a + k]["start"]))
    return found, len(ref)


def main() -> None:
    inputs = json.loads((RUN / "inputs.json").read_text())
    for item in inputs:
        verify_audio(item)
    rows, pooled = [], {}
    for path in sorted((RUN / "out").glob("*.json")):
        outputs = json.loads(path.read_text())
        for item in inputs:
            words = timed_words(outputs[item["id"]]) if item["id"] in outputs else None
            if words is None:
                continue
            reference = sorted(item["reference"], key=lambda w: w["start"])
            found, total = offsets([w for w in reference if token(w["text"])], words)
            pooled.setdefault(path.stem, []).extend(found)
            rows.append({"engine": path.stem, "id": item["id"], "paired": len(found), "referenceWords": total,
                         "medianOffset": statistics.median(found) if found else None})
    (RUN / "timing.json").write_text(json.dumps(rows, indent=1))
    print("Start time of each word against the reference, over words paired by text. Lower is better.")
    print("%-22s%10s%14s%12s%12s" % ("engine", "paired", "median (s)", "<= 0.25 s", "<= 0.5 s"))
    for engine, found in pooled.items():
        if not found:
            print(f"{engine:<22}{0:>10}   No matching words to time")
            continue
        print("%-22s%10d%14.3f%11.1f%%%11.1f%%" % (
            engine, len(found), statistics.median(found),
            100 * sum(f <= 0.25 for f in found) / len(found), 100 * sum(f <= 0.5 for f in found) / len(found)))


if __name__ == "__main__":
    main()
