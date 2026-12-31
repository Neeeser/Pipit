"""Check the saved transcript baselines without downloading models or audio."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
BENCH = ROOT / "Benchmarks"
MODELS = ("cohere-2", "cohere-2-nano", "parakeet")


class BaselineTests(unittest.TestCase):
    def test_shipping_models_have_every_meeting_and_current_call(self):
        baseline = json.loads((BENCH / "baselines.json").read_text())
        entries = baseline["entries"]
        manifest = json.loads((BENCH / "manifest.json").read_text())
        calls = {
            f"{meeting}-{variant['name']}" for meeting in manifest["calls"]["meetings"]
            for variant in manifest["calls"]["variants"]
        }
        self.assertEqual(len(manifest["suites"]["deciding"]), 14)
        self.assertEqual(len(calls), 30)
        self.assertEqual(baseline["tolerances"], {"attribution": 1, "der": 2, "tcpWer": 2, "wer": 1.5})
        expected = set()
        for engine in (*MODELS, "apple"):
            cases = set(manifest["suites"]["deciding"])
            if engine in MODELS:
                cases |= calls
            if engine == "parakeet":
                cases.update(manifest["suites"]["ami-core"])
            for case in cases:
                key = f"{engine}/local/{case}"
                expected.add(key)
                self.assertIn(key, entries)
                self.assertEqual(set(entries[key]), {"wer", "werNoFiller", "tcpWer", "der", "attribution", "repeatedNgrams"})
                self.assertNotIn(None, entries[key].values())
        self.assertEqual(set(entries), expected)
        pipeline = baseline["savedPipeline"]
        self.assertEqual(set(pipeline["models"]), {*MODELS, "apple"})
        self.assertEqual(set(pipeline["calls"]), calls)
        for case, tracks in pipeline["calls"].items():
            self.assertIn("mic", tracks, case)
            self.assertIn("remote", tracks, case)
            for track in tracks.values():
                self.assertRegex(track["sha256"], r"^[a-f0-9]{64}$", case)

    def test_parakeet_controls_never_overwrite_the_model_comparison(self):
        original = json.loads((BENCH / "baselines.json").read_text())
        config = original["savedPipeline"]
        suites = json.loads((BENCH / "manifest.json").read_text())["suites"]
        rows = []
        for meeting in suites["ami-core"]:
            key = f"parakeet/local/{meeting}"
            score = dict(original["entries"][key], meeting=meeting, wer=0)
            rows.append({
                "score": score, "engine": "parakeet", "diarizer": "local", "run": 1, "state": "complete",
                "transcriptionModels": [config["models"]["parakeet"]], "diarizationBackends": [config["diarizer"]],
                "speakerGrouping": "display-name", "sensorAttribution": "current",
            })
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            baseline = root / "baselines.json"
            baseline.write_text(json.dumps(original))
            results = root / "results.json"
            results.write_text(json.dumps(rows))
            command = [sys.executable, ROOT / "scripts/build-bench-baselines.py", results,
                       "--out", baseline, "--ami-controls"]
            subprocess.run(command, capture_output=True, text=True, check=True)
            expected = original
            for meeting in set(suites["ami-core"]) - set(suites["deciding"]):
                expected["entries"][f"parakeet/local/{meeting}"]["wer"] = 0
            self.assertEqual(json.loads(baseline.read_text()), expected)
            for row in rows:
                row["transcriptionModels"] = ["live"]
            results.write_text(json.dumps(rows))
            result = subprocess.run(command, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("different model", result.stderr)
            self.assertEqual(json.loads(baseline.read_text()), expected)

    def test_an_incomplete_campaign_cannot_erase_the_baselines(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            baseline = root / "baselines.json"
            original = (BENCH / "baselines.json").read_bytes()
            baseline.write_bytes(original)
            rows = root / "empty.json"
            rows.write_text("[]")
            result = subprocess.run(
                [sys.executable, ROOT / "scripts/build-bench-baselines.py", rows,
                 "--out", baseline, "--shipping-calls", root],
                capture_output=True, text=True,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("missing", result.stderr)
            self.assertEqual(baseline.read_bytes(), original)


if __name__ == "__main__":
    unittest.main()
