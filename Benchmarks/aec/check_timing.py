"""Exercise both signs of capture delay with public AEC Challenge speech."""

import argparse
import json
import subprocess
from pathlib import Path

import numpy as np
from scipy.signal import correlate

import candidates
import harness
import metrics


def place(audio: np.ndarray, frames: int) -> np.ndarray:
    """Move the recording clock without wrapping a syllable around either edge."""
    moved = np.zeros_like(audio)
    if abs(frames) < len(audio):
        if frames >= 0:
            moved[frames:] = audio[: len(audio) - frames]
        else:
            moved[:frames] = audio[-frames:]
    return moved


def peak_delay(echo: np.ndarray, remote: np.ndarray) -> int:
    correlation = correlate(echo, remote, method="fft")
    if not np.max(np.abs(correlation)) > 0:
        raise ValueError("Cannot measure a delay on silence")
    return int(np.argmax(np.abs(correlation))) - len(remote) + 1


def evaluate(case: harness.Case, work: Path, delay_ms: int) -> dict:
    assert case.truth is not None
    echo_path = harness.CACHE / "synthetic/echo_signal" / f"echo_fileid_{case.id[3:]}.wav"
    echo, remote, local = map(candidates.read, (echo_path, case.ref, case.truth))
    n = min(map(len, (echo, remote, local)))
    echo, remote, local = echo[:n], remote[:n], local[:n]
    shift = peak_delay(echo, remote) - round(delay_ms * harness.RATE / 1000)
    played = place(remote, shift)
    quiet = np.zeros_like(echo)
    # One path throughout. Leave each source at its recorded relative level.
    # The first third is echo alone, the second has both speakers, the last
    # is the local speaker alone. All three cover exactly the same samples
    # for every delay and binary.
    mic = np.concatenate((echo, echo + local, local))
    reference = np.concatenate((played, played, quiet))
    scale = max(1.0, float(np.max(np.abs(mic))) / 0.95)
    directory = work / f"{case.id}_{delay_ms}"
    candidates.write(directory / "mic.wav", mic / scale)
    candidates.write(directory / "reference.wav", reference)
    out = directory / "clean.wav"
    report = directory / "report.json"
    subprocess.run([str(candidates.PIPIT_EVAL), "aec", "--mic", str(directory / "mic.wav"),
                    "--reference", str(directory / "reference.wav"), "--out", str(out),
                    "--json", str(report)], check=True, stdout=subprocess.DEVNULL)
    result = json.loads(report.read_text())
    clean = candidates.read(out) * scale
    if len(clean) != len(mic):
        raise ValueError(f"{case.id} changed length by {len(clean) - len(mic)} samples")
    # Count the signal a user would actually get if the app rejects a cleanup.
    if result["decision"] != "cleaned":
        clean = mic
    drop = metrics.echo_removed_db(echo, clean[:n], echo, -50)
    loss = metrics.echo_removed_db(local, clean[2*n:], local, -50)
    quality = metrics.si_sdr_db(clean[n:2*n], local)
    if not np.isfinite([drop, loss, quality]).all():
        raise ValueError(f"{case.id} has no usable speech for at least one score")
    return {"case": case.id, "delayMS": delay_ms, "decision": result["decision"],
            "referenceShiftSamples": shift, "echoRemovedDB": drop,
            "localLossDB": loss, "overlapSiSdrDB": quality}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work", type=Path, required=True)
    parser.add_argument("--limit", type=int, default=8)
    args = parser.parse_args()
    cases = harness.synthetic_cases(args.limit)
    if args.limit < 1 or len(cases) != args.limit:
        parser.error("Fetch the requested number of synthetic cases with Benchmarks/aec/fetch.py")
    rows = []
    for delay in (-30, 0, 70):
        batch = [evaluate(case, args.work, delay) for case in cases]
        rows.extend(batch)
        cleaned = sum(row["decision"] == "cleaned" for row in batch)
        medians = " ".join(f"{key}={np.median([r[key] for r in batch]):.2f}"
                           for key in ("echoRemovedDB", "localLossDB", "overlapSiSdrDB"))
        print(f"{delay:+} ms   cleaned {cleaned}/{len(batch)}   medians   {medians}", flush=True)
    (args.work / "timing.json").write_text(json.dumps(rows, indent=2, allow_nan=False) + "\n")


if __name__ == "__main__":
    main()
