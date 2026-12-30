#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.10"
# dependencies = ["numpy>=1.26", "soundfile>=0.12"]
# ///
"""Check whether a meeting transcriber hears a single reply in a quiet window.

    Benchmarks/engines/check_replies.py generate .build/replies
    Benchmarks/engines/check_replies.py score .build/replies --binary .build/debug/pipit-eval --out .build/before.json

Generate once on macOS, listen to the files, then score the same files with
each build. Installed voices vary. Keep the local audio out of the repository.
The two mixes of each utterance vary both voice level and background noise.
They are paired examples. Report pickup of the background announcement
separately from words on noise or silence.

For a second set with different voices and words, use
`generate .build/levels --levels`. Only the reply level changes within
each pair. Score this set separately from the original examples.
"""

import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile

import numpy as np
import soundfile as sf

RATE = 16_000


def speak(directory, voice, text):
    path = directory / "turn.wav"
    subprocess.run(["say", "-v", voice, "-r", "200", "-o", path, "--data-format=LEI16@16000", text], check=True)
    audio, rate = sf.read(path)
    if rate != RATE or audio.ndim != 1:
        raise ValueError(f"Expected mono audio at {RATE} Hz for {voice}")
    active = np.flatnonzero(np.abs(audio) > np.max(np.abs(audio)) * 0.005)
    if not len(active):
        raise ValueError(f"{voice} rendered silence for {text!r}")
    return audio[max(0, active[0] - 160) : active[-1] + 161]


def generate(directory, levels=False):
    directory.mkdir(parents=True, exist_ok=False)
    rng = np.random.default_rng(854)
    cases = []

    def add(key, signal, peak=-38, noise=-72, offset=18, expected="", background=None, shared_noise=None):
        audio = shared_noise.copy() if shared_noise is not None else rng.standard_normal(35 * RATE) * 10 ** (noise / 20)
        if background is not None:
            audio += background
        start = offset * RATE
        end = start + len(signal)
        audio[start:end] += signal * (10 ** (peak / 20) / max(1e-9, np.max(np.abs(signal))))
        path = directory / f"{key}.wav"
        sf.write(path, audio, RATE, subtype="PCM_16")
        cases.append(dict(file=path.name, expected=expected, start=start / RATE, end=end / RATE,
                          peakDBFS=peak if expected else None,
                          sha256=hashlib.sha256(path.read_bytes()).hexdigest()))

    with tempfile.TemporaryDirectory(dir=directory) as scratch:
        if levels:
            for voice in ("Moira", "Rishi"):
                for index, text in enumerate(("Right.", "Wait.", "Great.", "Fine.", "Bye.")):
                    signal = speak(Path(scratch), voice, text)
                    shared_noise = rng.standard_normal(35 * RATE) * 10 ** (-68 / 20)
                    for peak in (-36, -21):
                        add(f"{voice}-{index}-{abs(peak)}", signal, peak=peak,
                            offset=1 + 8 * index, expected=text, shared_noise=shared_noise)
        else:
            for voice, last in [("Samantha", "Thanks."), ("Daniel", "Sure.")]:
                for index, text in enumerate(["Hey.", "Hi.", "Yes.", "No.", last]):
                    signal = speak(Path(scratch), voice, text)
                    for peak, noise in [(-38, -72), (-23, -92)]:
                        add(f"{voice}-{index}-{abs(peak)}", signal, peak, noise, 7 + 3 * index, text)

            time = np.arange(RATE // 3)
            click = np.zeros(RATE // 4)
            click[20] = 1
            add("near-silence", np.zeros(RATE // 4), noise=-130)
            add("click", click)
            add("keys", np.tile(rng.normal(size=1600) * np.exp(-np.arange(1600) / 200), 3))
            add("tone", np.sin(time * 2 * np.pi * 440 / RATE))
            add("hiss", rng.normal(size=len(time)))
            add("thump", np.sin(time * 2 * np.pi * 85 / RATE) * np.exp(-time / 1500))
            add("rustle", np.convolve(rng.normal(size=len(time)), np.ones(32) / 32, mode="same") * np.hanning(len(time)))
            add("steady-noise", np.zeros(len(time)), noise=-55)
            # This low background voice belongs to neither participant.
            add("background", speak(Path(scratch), "Karen", "Next stop."), peak=-58)

            # The same incidental sounds with and without a participant replying.
            background = np.zeros(35 * RATE)
            for second in (6, 25):
                background[second * RATE : second * RATE + 640] = rng.normal(0, 0.005, 640)
            background[9 * RATE] = 0.5
            add("interruptions", np.zeros(RATE // 4), background=background)
            add("reply-over-noise", speak(Path(scratch), "Samantha", "Yes."), peak=-23,
                expected="Yes.", background=background)
            # A louder handling noise should neither suppress a reply nor earn
            # a word of its own.
            knock = np.zeros(35 * RATE)
            time = np.arange(3 * RATE // 50)
            knock[11 * RATE : 11 * RATE + len(time)] = 0.08 * np.sin(time * 2 * np.pi * 150 / RATE) * np.hanning(len(time))
            add("knock", np.zeros(RATE // 4), background=knock)
            add("reply-with-knock", speak(Path(scratch), "Daniel", "Hey."), peak=-23,
                expected="Hey.", background=knock)

    (directory / "truth.json").write_text(json.dumps(cases, indent=2) + "\n")
    print(f"Generated {len(cases)} windows in {directory}")


def normalize(text):
    return "".join(c for c in text.casefold() if c.isalnum())


def score(directory, binary, engine, out):
    cases = json.loads((directory / "truth.json").read_text())
    with tempfile.TemporaryDirectory(dir=directory) as scratch:
        path = Path(scratch) / "result.json"
        command = [binary, "asr", "--engine", engine, "--json", path]
        for case in cases:
            audio = directory / case["file"]
            if hashlib.sha256(audio.read_bytes()).hexdigest() != case["sha256"]:
                raise ValueError(f"The audio has changed since generation: {audio}")
            command.extend(["--audio", audio])
        subprocess.run(command, check=True, stdout=subprocess.DEVNULL)
        outputs = json.loads(path.read_text())

    for case, result in zip(cases, outputs, strict=True):
        if Path(result["file"]).name != case["file"]:
            raise ValueError(f"Missing result for {case['file']}")
        text, words = result["text"], result["words"]
        case.update(text=text, words=words)
        expected = normalize(case["expected"])
        if expected:
            case["correct"] = normalize(text) == expected
            case["timed"] = (case["correct"] and len(words) == 1 and normalize(words[0]["text"]) == expected
                             and words[0]["end"] > words[0]["start"]
                             and all(abs(words[0][edge] - case[edge]) <= 0.25 for edge in ("start", "end")))
        else:
            # A distant announcement contains intelligible words. Hearing
            # them is different from inventing a word during silence.
            key = "backgroundPickup" if case["file"] == "background.wav" else "falseWord"
            case[key] = bool(text.strip() or words)

    out.write_text(json.dumps(dict(engine=engine, cases=cases), indent=2, ensure_ascii=False) + "\n")
    replies = [c for c in cases if c["expected"]]
    controls = [c for c in cases if "falseWord" in c]
    background = [c for c in cases if "backgroundPickup" in c]
    print(f"Exact replies: {sum(c['correct'] for c in replies)}/{len(replies)}")
    print(f"Exact replies with both edges within 250 ms: {sum(c['timed'] for c in replies)}/{len(replies)}")
    if controls:
        print(f"Noise or silence with any transcript: {sum(c['falseWord'] for c in controls)}/{len(controls)}")
    if background:
        print(f"Background speech picked up: {sum(c['backgroundPickup'] for c in background)}/{len(background)}")
    print(f"Per-file details in {out}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    create = commands.add_parser("generate")
    create.add_argument("directory", type=Path)
    create.add_argument("--levels", action="store_true", help="Compare voice levels over identical background noise")
    evaluate = commands.add_parser("score")
    evaluate.add_argument("directory", type=Path)
    evaluate.add_argument("--binary", type=Path, required=True)
    evaluate.add_argument("--engine", default="cohere-2-clean")
    evaluate.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    if args.command == "generate":
        generate(args.directory, levels=args.levels)
    else:
        score(args.directory, args.binary, args.engine, args.out)
