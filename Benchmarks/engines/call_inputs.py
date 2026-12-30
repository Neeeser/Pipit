"""Check the audio behind a score and flag words heard on the other headset."""

import hashlib
import json
import re
from collections import defaultdict
from pathlib import Path


def digest(path: Path) -> str:
    with path.open("rb") as audio:
        return hashlib.file_digest(audio, "sha256").hexdigest()


def verify_audio(item: dict) -> None:
    path = Path(item["wav"])
    if digest(path) != item.get("sha256"):
        raise ValueError(f"{path.name} differs from the input list. Rebuild inputs in a fresh ENGINE_RUN.")


def check_resume(run: Path, items: list[dict]) -> None:
    """Engine runners resume by track ID, which stays the same across remixes."""
    if not any((run / "out").glob("*.json")):
        return
    previous = run / "inputs.json"
    if not previous.exists() or json.loads(previous.read_text()) != items:
        raise ValueError("This run has outputs for different inputs. Set ENGINE_RUN to a new directory.")


def possible_bleed(output: list[dict], expected: list[dict], other: list[dict]) -> list[float]:
    """Times to audition, never a discount on the strict error count.

    A nearby match on both headsets is inconclusive. Count each word on the
    opposite track at most once, even if the recognizer repeats it.
    """
    def index(words: list[dict]) -> dict[str, list[float]]:
        times = defaultdict(list)
        for word in words:
            times[word["text"].strip().casefold().strip(".,!?")].append(word["start"])
        return times

    target, opposite = index(expected), index(other)
    times = []
    for word in sorted(output, key=lambda w: w["start"]):
        token = word["text"].strip().casefold().strip(".,!?")
        if not re.fullmatch(r"[^\W\d_]{3,}", token):
            continue
        start = word["start"]
        if any(abs(t - start) <= 0.5 for t in target[token]):
            continue
        matches = [t for t in opposite[token] if abs(t - start) <= 0.5]
        if matches:
            opposite[token].remove(min(matches, key=lambda t: abs(t - start)))
            times.append(start)
    return times
