#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.10,<3.14"
# dependencies = ["numpy>=1.26", "scipy>=1.11", "soundfile>=0.12"]
# ///
"""Make a short two-track call with quiet replies and a voice in the background.

    Benchmarks/live/generate.py .build/short-call
    scripts/eval.sh live-session --meeting .build/short-call --truth .build/short-call/truth.json --engine parakeet --pace 1

Listen to the WAVs on this Mac before comparing engines. The installed macOS
voices can change between releases. Keep the same generated files for all runs.
"""

import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile

import numpy as np
import soundfile as sf

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "calls"))
from callsim import RATE, echo_correlation  # noqa: E402

REMOTE_START = 0.5
# Time on the call, track, words, target RMS level in dBFS, speaking rate.
# Each participant speaks one word at a time so its bounds come from the
# rendered samples. The background voice belongs to neither participant.
SCRIPT = [
    (0.8, "remote", "Ready?", -20, 180),
    (2.0, "mic", "Yes.", -21, 180),
    (4.2, "remote", "Monday?", -21, 180),
    (4.6, "mic", "Tuesday.", -24, 180),
    (7.2, "background", "Next stop, the central station.", -55, 170),
    (11.0, "mic", "Morning?", -39, 180),
    (12.4, "remote", "No.", -36, 180),
    (14.8, "remote", "Afternoon?", -23, 180),
    (17.0, "mic", "Perfect.", -25, 180),
    (19.6, "remote", "Confirmed?", -23, 180),
    # Start on a detector boundary and stop immediately after the answer.
    (85 * 0.256, "mic", "Yes.", -24, 400),
]
VOICES = {"mic": "Samantha", "remote": "Daniel", "background": "Karen"}


def render(work, role, text, level, speed):
    aiff, wav = work / "turn.aiff", work / "turn.wav"
    subprocess.run(["say", "-v", VOICES[role], "-r", str(speed), "-o", aiff, text], check=True)
    subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff, wav], check=True)
    samples, rate = sf.read(wav)
    if rate != RATE or samples.ndim != 1:
        raise ValueError(f"Expected mono speech at {RATE} Hz.")
    # Remove synthesizer silence. Keep 10 ms either side for soft consonants.
    peak = np.abs(samples).max()
    active = np.flatnonzero(np.abs(samples) > peak * 0.005)
    if not len(active):
        raise ValueError(f"Voice {VOICES[role]} produced no speech.")
    samples = samples[max(0, active[0] - 160) : active[-1] + 161]
    rms = np.sqrt(np.mean(samples ** 2))
    gain = min(0.99 / peak, 10 ** (level / 20) / rms)
    return samples * gain


def generate(directory):
    directory.mkdir(parents=True, exist_ok=False)
    audio = {"mic": np.empty(0), "remote": np.empty(0)}
    words, turns, background = [], [], []
    with tempfile.TemporaryDirectory(dir=directory) as scratch:
        for start, role, text, level, speed in SCRIPT:
            samples = render(Path(scratch), role, text, level, speed)
            target = "mic" if role == "background" else role
            track = audio[target]
            position = round(start * RATE)
            if position < len(track):
                raise ValueError(f"Same-track overlap before {text!r}. Check the installed voice.")
            audio[target] = np.concatenate((track, np.zeros(position - len(track)), samples))
            span = dict(speaker=role, start=position / RATE, end=len(audio[target]) / RATE)
            if role == "background":
                background.append(dict(**span, text=text))
            else:
                turns.append(span)
                words.append(dict(**span, text=text, truncated=False))

    length = max(map(len, audio.values()))
    files = {}
    for role, track in audio.items():
        path = directory / f"{role}.wav"
        start = 0 if role == "mic" else round(REMOTE_START * RATE)
        sf.write(path, np.pad(track, (0, length - len(track)))[start:], RATE, subtype="PCM_16")
        recorded, _ = sf.read(path)
        audio[role] = np.pad(recorded, (start, 0))
        files[role] = dict(name=path.name, sha256=hashlib.sha256(path.read_bytes()).hexdigest())

    correlation, lag = echo_correlation(audio["mic"], audio["remote"])
    common = dict(meeting="short-replies", windowSeconds=length / RATE)
    truth = dict(**common, source="macOS say", speakers=list(audio), agentToSpeaker={"A": "mic", "B": "remote"},
                 words=words, turns=turns, background=background)
    case = dict(**common, case="short-replies", variant="headphones", localAgent="A", localSpeaker="mic",
                files=files, echo=dict(correlation=correlation, correlationLagSeconds=lag, reachedTarget=True),
                farEnd=dict(startSeconds=REMOTE_START, lostSeconds=0))
    reference = directory / "truth.json"
    reference.write_text(json.dumps(truth, indent=2) + "\n")
    case["truthSHA256"] = hashlib.sha256(reference.read_bytes()).hexdigest()
    (directory / "case.json").write_text(json.dumps(case, indent=2) + "\n")
    print(f"Wrote {len(words)} replies over {length / RATE:.2f} seconds in {directory}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, help="New folder for the WAVs and their reference")
    generate(parser.parse_args().directory)
