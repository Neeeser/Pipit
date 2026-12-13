"""Force-align known text against every engine track with Pipit's CTC aligner.

    python3 Benchmarks/engines/align_tracks.py --support DIR --label NAME [--text reference|<engine>]
        [--piece-seconds N]

Measures the aligner on its own, apart from any transcriber. `--text reference`
aligns the reference words; `--text <engine>` aligns the words an engine wrote
in out/<engine>.json, so the aligner also meets recognition errors. Each track
is cut into pieces of about `--piece-seconds` (300 by default, the length a
text-only cloud transcript is chunked to, `LocalAlignmentTuning.chunkSeconds`),
at the widest pause between reference words near each mark. Every piece runs
`pipit-eval align --support DIR` in its own process, so each timing includes
the model load, and `/usr/bin/time -l` records the peak resident memory.
`--support` picks the Application Support folder whose `Models` the aligner is
read from, which is how two builds of the model are compared without changing
the app.

Writes out/<label>.json in the format `score_timing.py` reads, and
align-runs/<label>.json with each piece's audio length, processing seconds and
peak memory.
"""

import argparse
import json
import os
import re
import subprocess
import tempfile
from pathlib import Path

HERE = Path(__file__).parent
RUN = Path(os.environ.get("ENGINE_RUN", "~/Library/Caches/pipit-bench/engines")).expanduser()
BIN = HERE.parents[1] / ".build/out/Products/Release/pipit-eval"
# `pipit-eval align` prints each segment as "%8.2f –%8.2f  text" and each of
# its words indented by four more as "    %7.2f –%7.2f text", so under 1,000 s
# a word line starts with at least five spaces and a segment line with at most
# four.
WORD_LINE = re.compile(r"^ {5,}(-?\d+\.\d+) –\s*(-?\d+\.\d+) (.*)$")


def cut_points(reference: list[dict], duration: float, piece: float) -> list[float]:
    """Piece boundaries at the widest reference pause within a tenth of a piece of each mark."""
    slack = piece / 10
    cuts, mark = [0.0], piece
    while mark < duration - slack:
        gaps = [(b["start"] - a["end"], (a["end"] + b["start"]) / 2)
                for a, b in zip(reference, reference[1:]) if abs(b["start"] - mark) <= slack]
        cuts.append(max(gaps)[1] if gaps else mark)
        mark = cuts[-1] + piece
    return cuts + [duration]


def run_piece(wav: str, start: float, end: float, words: list[str], support: str) -> dict:
    with tempfile.TemporaryDirectory() as scratch:
        piece, text = Path(scratch) / "piece.wav", Path(scratch) / "text.txt"
        subprocess.run(["ffmpeg", "-v", "error", "-y", "-ss", f"{start:.3f}", "-to", f"{end:.3f}", "-i", wav,
                        "-ac", "1", "-ar", "16000", str(piece)], check=True)
        text.write_text(" ".join(words))
        done = subprocess.run(["/usr/bin/time", "-l", str(BIN), "align", "--support", support,
                               "--audio", str(piece), "--transcript", str(text)],
                              check=True, capture_output=True, text=True)
    timed = []
    for line in done.stdout.splitlines():
        if match := WORD_LINE.match(line):
            timed.append({"start": float(match[1]) + start, "end": float(match[2]) + start, "text": match[3].strip()})
    seconds = float(re.search(r"^processing\s+([\d.]+)s", done.stdout, re.M)[1])
    peak = int(re.search(r"(\d+)\s+maximum resident set size", done.stderr)[1])
    return {"words": timed, "processingSeconds": seconds, "peakResidentBytes": peak}


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--support", required=True)
    parser.add_argument("--label", required=True)
    parser.add_argument("--text", default="reference")
    parser.add_argument("--piece-seconds", type=float, default=300.0)
    args = parser.parse_args()
    out_path, runs_path = RUN / "out" / f"{args.label}.json", RUN / "align-runs" / f"{args.label}.json"
    out_path.parent.mkdir(exist_ok=True)
    runs_path.parent.mkdir(exist_ok=True)
    done = json.loads(out_path.read_text()) if out_path.exists() else {}
    runs = json.loads(runs_path.read_text()) if runs_path.exists() else {}
    source = None if args.text == "reference" else json.loads((RUN / "out" / f"{args.text}.json").read_text())
    for item in json.loads((RUN / "inputs.json").read_text()):
        if item["id"] in done:
            continue
        reference = sorted(item["reference"], key=lambda w: w["start"])
        duration = float(subprocess.run(
            ["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", item["wav"]],
            check=True, capture_output=True, text=True).stdout)
        words = reference if source is None else source[item["id"]]["segments"]
        cuts = cut_points(reference, duration, args.piece_seconds)
        timed, pieces = [], []
        for start, end in zip(cuts, cuts[1:]):
            inside = [w["text"].strip() for w in words if start <= w["start"] < end and w["text"].strip()]
            if not inside:
                continue
            result = run_piece(item["wav"], start, end, inside, args.support)
            aligned = result.pop("words")
            timed.extend(aligned)
            pieces.append({"start": start, "end": end, "inputWords": len(inside),
                           "alignedWords": len(aligned), **result})
        done[item["id"]] = {"segments": timed}
        runs[item["id"]] = pieces
        out_path.write_text(json.dumps(done))
        runs_path.write_text(json.dumps(runs, indent=1))
        print("%s %s: %d pieces, %d words, %.1f s" % (
            args.label, item["id"], len(pieces), len(timed), sum(p["processingSeconds"] for p in pieces)), flush=True)


if __name__ == "__main__":
    main()
