#!/usr/bin/env python3
"""Build score limits from complete pipit-eval bench runs.

Use --shipping-calls DIR to refresh the model comparison or --ami-controls
for Parakeet's additional checks. For other configurations use --out FILE.
Keep existing tolerances and aggregate repeats like BenchAggregate.deciding.
"""

import argparse
import json
import math
from pathlib import Path
from typing import Optional

BENCHMARKS = Path(__file__).resolve().parents[1] / "Benchmarks"
COMMITTED = BENCHMARKS / "baselines.json"
SAVED_MODELS = {
    "parakeet": "fluidaudio-parakeet-tdt-v3",
    "cohere-2": "fluidvoice-cohere-transcribe-2-coreml-8bit",
    "cohere-2-nano": "fluidvoice-cohere-transcribe-2-nano-coreml-8bit",
    "apple": "apple-speechanalyzer",
}
DIARIZER = "fluidaudio-nemotron3-offline-0.18.7"
DEFAULT_TOLERANCES = {"attribution": 1.0, "der": 2.0, "tcpWer": 2.0, "wer": 1.5}


def deciding(scores: list[dict]) -> dict:
    """The baseline entry for one key, over however many runs wrote it.

    Mirrors `BenchAggregate.deciding`: the compared numbers are the mean of the
    runs and the repeat budget is the worst of them, so a file written with
    `--repeats 3` records what the gate will compute from three runs.
    """
    ders = [score["der"] for score in scores if score.get("der") is not None]
    tcps = [score["tcpWer"] for score in scores if score.get("tcpWer") is not None]
    return {
        "attribution": mean(score["attribution"] for score in scores),
        "der": mean(ders) if ders else None,
        # The repeat budget a later run may not exceed.
        "repeatedNgrams": max(score.get("repeatedNgrams", 0) for score in scores),
        "tcpWer": mean(tcps) if tcps else None,
        "wer": mean(score["wer"] for score in scores),
        "werNoFiller": mean(score["werNoFiller"] for score in scores),
    }


def mean(values) -> float:
    values = list(values)
    return sum(values) / len(values)


def saved_pipeline(runs: dict[str, list[dict]], directory: Optional[Path], existing: dict) -> dict:
    manifest = json.loads((BENCHMARKS / "manifest.json").read_text())
    deciding = manifest["suites"]["deciding"]
    calls = {
        f"{meeting}-{variant['name']}" for meeting in manifest["calls"]["meetings"]
        for variant in manifest["calls"]["variants"]
    }
    required = {f"{engine}/local/{case}" for engine in SAVED_MODELS for case in deciding}
    required.update(f"{engine}/local/{case}" for engine in SAVED_MODELS if engine != "apple" for case in calls)
    if directory is None:
        core = set(manifest["suites"]["ami-core"])
        for shared in core.intersection(deciding):
            runs.pop(f"parakeet/local/{shared}", None)
        required = {f"parakeet/local/{case}" for case in core.difference(deciding)}
        if "savedPipeline" not in existing:
            raise ValueError("Refresh the model comparison before updating the AMI controls.")
    if required != runs.keys():
        raise ValueError(f"Campaign is missing {len(required - runs.keys())} cases and has "
                         f"{len(runs.keys() - required)} unexpected cases. Check the engines and suites.")

    files = {}
    repeats = {}
    for key, rows in runs.items():
        sample = rows[0]
        suite = "calls" if sample["score"]["meeting"] in calls else "deciding"
        count = repeats.setdefault((sample["engine"], suite), len(rows))
        if sorted(row["run"] for row in rows) != list(range(1, count + 1)):
            raise ValueError(f"{key} has missing or duplicate run numbers.")
        for row in rows:
            score = row["score"]
            if (row.get("speakerGrouping") != "display-name" or row.get("sensorAttribution") != "current"
                    or row["transcriptionModels"] != [SAVED_MODELS[row["engine"]]]
                    or row["diarizationBackends"] != [DIARIZER]):
                raise ValueError(f"{key} used a different model or scoring mode. Rerun the saved transcript suite.")
            metrics = (score[name] for name in ("wer", "werNoFiller", "tcpWer", "der", "attribution"))
            if not all(type(value) in (int, float) and math.isfinite(value) for value in metrics):
                raise ValueError(f"{key} has invalid scores.")
            if type(score["repeatedNgrams"]) is not int or score["repeatedNgrams"] < 0:
                raise ValueError(f"{key} has an invalid count of repeated passages.")
            case = score["meeting"]
            if case not in calls:
                continue
            desc = json.loads((directory / case / "case.json").read_text())
            call = row["call"]
            if (desc["case"] != case or desc["generatorVersion"] != 3
                    or call["generatedEchoCorrelation"] != desc["echo"]["correlation"]
                    or call.get("echoToLocalVoiceDB") != desc["echo"].get("echoToLocalVoiceDB")
                    or row.get("callFiles") != desc["files"]):
                raise ValueError(f"{case} used a different mix. Supply the version 3 calls that produced these scores.")
            files[case] = desc["files"]
    if directory is None:
        return existing["savedPipeline"]
    return {"models": SAVED_MODELS, "diarizer": DIARIZER, "calls": files}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("results", nargs="+", type=Path, help="bench --out files")
    parser.add_argument("--out", type=Path, default=COMMITTED)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--shipping-calls", type=Path, help="Directory with the 30 generated call folders")
    mode.add_argument("--ami-controls", action="store_true", help="Only update the extra ami-core cases")
    args = parser.parse_args()
    refreshing = bool(args.shipping_calls or args.ami_controls)

    try:
        existing = json.loads(args.out.read_text()) if args.out.exists() else {}
        if (args.out.resolve() == COMMITTED or "savedPipeline" in existing) and not refreshing:
            parser.error("Use --shipping-calls or --ami-controls, or choose a different --out file.")
        runs: dict[str, list[dict]] = {}
        for path in args.results:
            for row in json.loads(path.read_text()):
                key = f"{row['engine']}/{row['diarizer']}/{row['score']['meeting']}"
                if row.get("state") != "complete":
                    parser.error(f"{key} did not finish. Resume the benchmark before recording a baseline.")
                runs.setdefault(key, []).append(row)

        document = {"tolerances": existing.get("tolerances", DEFAULT_TOLERANCES)}
        entries = {}
        if refreshing:
            document["savedPipeline"] = saved_pipeline(runs, args.shipping_calls, existing)
            # Each campaign preserves the scores from the other one.
            entries.update({key: entry for key, entry in existing.get("entries", {}).items()
                            if args.ami_controls or key.startswith("parakeet/local/")})
        if not runs:
            parser.error("The result files contain no scores.")
        for key, rows in runs.items():
            entry = deciding([row["score"] for row in rows])
            prior = existing.get("entries", {}).get(key)
            if refreshing and prior and entry["repeatedNgrams"] > prior["repeatedNgrams"]:
                parser.error(f"{key} exceeded its repeat budget. Check the transcript before refreshing the baseline.")
            entries[key] = entry
        document["entries"] = entries
        data = json.dumps(document, indent=2, sort_keys=True, allow_nan=False)
    except (KeyError, ValueError, TypeError, OSError) as error:
        parser.error(f"Cannot build the baselines. Check the result files and call folders. {error}")
    args.out.write_text(data + "\n")
    print(f"Wrote {len(entries)} baselines to {args.out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
