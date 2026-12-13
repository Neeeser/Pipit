#!/usr/bin/env python3
"""Writes the tokenizer Pipit's forced aligner spells transcripts with.

Downloads `tokenizer.json` from `nvidia/parakeet-ctc-0.6b` at a pinned
revision, checks its SHA-256, and rewrites its merges from pairs
(`["a", "b"]`) to the `"a b"` strings FluidAudio's tokenizer parser reads.
Nothing else changes. See `Sources/PipitLocalAI/AlignerTokenizer.swift` for
why Pipit does not use the tokenizer that comes with the model's Core ML
conversion.

Usage: python3 scripts/make-aligner-tokenizer.py
"""

import hashlib
import json
import urllib.request
from pathlib import Path

REVISION = "ad09ba1cc62743fbc9814de5d2016fca9096485a"
SHA256 = "f3f1dd45c3889ed2b5bf67180caf05f51d7d7e4948c20e5f24d8c24df9cc47aa"
URL = f"https://huggingface.co/nvidia/parakeet-ctc-0.6b/resolve/{REVISION}/tokenizer.json"
OUT = Path(__file__).resolve().parents[1] / "Sources/PipitLocalAI/Resources/AlignerTokenizer/tokenizer.json"


def main() -> None:
    with urllib.request.urlopen(URL) as response:
        data = response.read()
    digest = hashlib.sha256(data).hexdigest()
    if digest != SHA256:
        raise SystemExit(f"tokenizer.json has SHA-256 {digest}, expected {SHA256}")
    tokenizer = json.loads(data)
    model = tokenizer["model"]
    # A piece never holds a space (SentencePiece writes it as U+2581), so
    # joining a pair with one is lossless.
    if any(" " in piece for piece in model["vocab"]):
        raise SystemExit("a vocabulary piece contains a space; the string form would be ambiguous")
    model["merges"] = [f"{first} {second}" for first, second in model["merges"]]
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(json.dumps(tokenizer, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    print(f"wrote {OUT.relative_to(OUT.parents[4])}: {len(model['vocab'])} pieces, {len(model['merges'])} merges")


if __name__ == "__main__":
    main()
