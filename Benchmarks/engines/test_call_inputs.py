import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import call_inputs
import score_timing


class CallInputsTests(unittest.TestCase):
    def test_ambiguous_words_need_evidence_from_the_other_channel(self):
        def word(text: str, start: float) -> dict:
            return {"text": text, "start": start, "end": start + 0.3}

        output = [word("Lower", 5), word("shelf", 6), word("shelf", 6.1), word("item", 8), word("new", 9)]
        expected = [word("lower", 5.1)]
        other = [word("lower", 5.1), word("SHELF.", 6.1), word("item", 14)]
        self.assertEqual(call_inputs.possible_bleed(output, expected, other), [6])
        self.assertEqual(call_inputs.possible_bleed([], expected, other), [])

    def test_a_new_audio_hash_cannot_inherit_an_old_transcript(self):
        with TemporaryDirectory() as folder:
            run = Path(folder)
            (run / "out").mkdir()
            (run / "out/engine.json").write_text("{}")
            original = [{"id": "left", "sha256": "abc"}]
            (run / "inputs.json").write_text(json.dumps(original))
            call_inputs.check_resume(run, original)
            with self.assertRaisesRegex(ValueError, "ENGINE_RUN"):
                call_inputs.check_resume(run, [{"id": "left", "sha256": "changed"}])

    def test_timing_rejects_changed_audio_and_marks_zero_matches_unscored(self):
        with TemporaryDirectory() as folder:
            run = Path(folder)
            wav = run / "left.wav"
            wav.write_bytes(b"before")
            item = {"id": "left", "wav": str(wav), "sha256": call_inputs.digest(wav),
                    "reference": [{"text": "one", "start": 0}]}
            (run / "inputs.json").write_text(json.dumps([item]))
            (run / "out").mkdir()
            out = run / "out/engine.json"
            out.write_text(json.dumps({"left": {"words": item["reference"]}}))
            with patch.object(score_timing, "RUN", run):
                wav.write_bytes(b"after")
                with self.assertRaisesRegex(ValueError, "ENGINE_RUN"):
                    score_timing.main()
                self.assertFalse((run / "timing.json").exists())
                wav.write_bytes(b"before")
                out.write_text(json.dumps({"left": {"words": [{"text": "two", "start": 0}]}}))
                score_timing.main()
                row = json.loads((run / "timing.json").read_text())[0]
                self.assertEqual(row["paired"], 0)
                self.assertIsNone(row["medianOffset"])

    def test_validate_the_recording_before_scoring(self):
        with TemporaryDirectory() as folder:
            path = Path(folder) / "audio.wav"
            path.write_bytes(b"edited")
            with self.assertRaisesRegex(ValueError, "audio.wav"):
                call_inputs.verify_audio({"wav": str(path), "sha256": "other"})
