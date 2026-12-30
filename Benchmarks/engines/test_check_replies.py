"""Check the brief-reply scorer without a speech model or installed voices."""

import hashlib
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import numpy as np
import soundfile as sf

import check_replies


class ReplyTests(unittest.TestCase):
    def test_heard_background_is_separate_from_words_on_noise(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cases = []
            outputs = []
            for name, text in [("background.wav", "Next stop."), ("click.wav", "Hello.")]:
                (root / name).write_bytes(b"fixture")
                cases.append(dict(file=name, expected="", sha256=hashlib.sha256(b"fixture").hexdigest()))
                outputs.append(dict(file=name, text=text, words=[]))
            (root / "truth.json").write_text(json.dumps(cases))

            def transcribe(command, **kwargs):
                command[command.index("--json") + 1].write_text(json.dumps(outputs))

            out = root / "result.json"
            with patch.object(check_replies.subprocess, "run", side_effect=transcribe):
                check_replies.score(root, "model", "engine", out)
            distant, noise = json.loads(out.read_text())["cases"]
            self.assertNotIn("falseWord", distant)
            self.assertTrue(distant["backgroundPickup"])
            self.assertTrue(noise["falseWord"])

    def test_levels_share_the_same_background_and_speech(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "levels"
            with patch.object(check_replies, "speak", return_value=np.ones(3200)):
                check_replies.generate(root, levels=True)
            cases = json.loads((root / "truth.json").read_text())
            self.assertEqual(len(cases), 20)
            for low, high in zip(cases[::2], cases[1::2], strict=True):
                self.assertEqual((low["expected"], low["start"]), (high["expected"], high["start"]))
                a, rate = sf.read(root / low["file"])
                b, _ = sf.read(root / high["file"])
                start, end = round(low["start"] * rate), round(low["end"] * rate)
                self.assertTrue((a[:start] == b[:start]).all())
                self.assertTrue((a[end:] == b[end:]).all())
                self.assertGreater(b[start:end].mean(), a[start:end].mean())
