import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

import call_inputs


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

    def test_validate_the_recording_before_scoring(self):
        with TemporaryDirectory() as folder:
            path = Path(folder) / "audio.wav"
            path.write_bytes(b"edited")
            with self.assertRaisesRegex(ValueError, "audio.wav"):
                call_inputs.verify_audio({"wav": str(path), "sha256": "other"})
