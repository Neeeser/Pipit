from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase
from unittest.mock import patch

import numpy as np

import check_timing
import harness
import metrics


class SpeechPreservationTests(TestCase):
    def test_muting_a_speaker_cannot_receive_a_perfect_score(self) -> None:
        speech = np.sin(np.arange(16000) * 0.02)
        with self.assertRaisesRegex(ValueError, "silent"):
            metrics.si_sdr_db(np.zeros_like(speech), speech)
        self.assertTrue(np.isfinite(metrics.si_sdr_db(speech + 0.05 * np.cos(np.arange(16000)), speech)))
        self.assertTrue(np.isnan(metrics.si_sdr_db(speech, np.zeros_like(speech))))


class RealCasesTests(TestCase):
    def test_device_ids_can_contain_underscores(self) -> None:
        with TemporaryDirectory() as folder, patch.object(harness, "CACHE", Path(folder)):
            root = Path(folder) / "real/clean"
            root.mkdir(parents=True)
            for device in ("unit", "unit_a_b"):
                for scenario in ("farend_singletalk", "nearend_singletalk", "doubletalk"):
                    for track in ("mic", "lpb"):
                        (root / f"{device}_{scenario}_{track}.wav").touch()
            with patch.object(harness.sf, "info") as info:
                info.return_value.duration = 1.0
                cases = harness.real_cases(None)
            self.assertEqual(
                [case.id for case in cases],
                ["unit_st", "unit_nst", "unit_dt", "unit_a_b_st", "unit_a_b_nst", "unit_a_b_dt"],
            )


class FreshAudioTests(TestCase):
    def test_a_rerun_processes_the_new_audio_in_the_same_work_directory(self) -> None:
        with TemporaryDirectory() as folder:
            root = Path(folder).resolve()
            case = harness.Case("one", "synthetic", root / "mic", root / "ref", root / "user", "dt", 10)
            for path in (case.mic, case.ref, case.truth):
                path.write_bytes(b"original")

            def run(mic: Path, ref: Path, out: Path) -> None:
                out.parent.mkdir(parents=True, exist_ok=True)
                out.write_bytes(mic.read_bytes())

            args = ["harness", "--tier", "synthetic", "--work", folder, "--no-aecmos"]
            with (
                patch.object(harness.sys, "argv", args),
                patch.object(harness.cand, "all_candidates", return_value={"test": run}),
                patch.object(harness, "synthetic_cases", return_value=[case]),
                patch.object(harness, "transcribe", return_value={}),
                patch.object(harness, "score_case", return_value={}),
                patch.object(harness, "aggregate", return_value={}),
            ):
                self.assertEqual(harness.main(), 0)
                case.mic.write_bytes(b"replacement")
                self.assertEqual(harness.main(), 0)
            self.assertEqual((root / "synthetic/out/test/one.wav").read_bytes(), b"replacement")

    def test_rejected_cleanup_is_scored_as_the_original_mic_for_playback(self) -> None:
        with TemporaryDirectory() as folder:
            root = Path(folder).resolve()
            case = harness.Case("one", "synthetic", root / "mic", root / "ref", root / "user", "dt", 10)
            args = ["harness", "--tier", "synthetic", "--work", folder, "--no-aecmos"]
            with (
                patch.object(harness.sys, "argv", args),
                patch.object(harness.cand, "all_candidates", return_value={"shipped": lambda *_: "skippedNoReference"}),
                patch.object(harness, "synthetic_cases", return_value=[case]),
                patch.object(harness, "transcribe", return_value={}),
                patch.object(harness, "score_case", return_value={}) as score,
                patch.object(harness, "aggregate", return_value={}),
            ):
                self.assertEqual(harness.main(), 0)
            self.assertEqual([call.args[1] for call in score.call_args_list],
                             [root / "synthetic/out/shipped/one.wav", case.mic])

    def test_a_new_cut_redecodes_the_source(self) -> None:
        with TemporaryDirectory() as folder, patch.object(harness.subprocess, "run") as run:
            path = Path(folder) / "cut.wav"
            path.touch()
            harness.decode(Path(folder) / "source.wav", path, 6, 2)
            run.assert_called_once()


class EchoScoringTests(TestCase):
    def test_each_reply_can_account_for_only_one_output_word(self) -> None:
        first = metrics.Word("right", 1, 1.2)
        second = metrics.Word("right", 2, 2.2)
        missing = metrics.transcript_score([first], [], [first, second])
        self.assertEqual((missing.kept, missing.lost), (1, 1))
        echo = metrics.transcript_score([first, second], [second], [first])
        self.assertEqual(echo.leaked_examples, [(2, "right")])

    def test_clip_without_a_local_reference_cannot_improve_the_loss_rate(self) -> None:
        row = {"seconds": 60, "leaked": 0, "lost": 1, "kept": 2, "truthWords": 3}
        empty = {**row, "lost": 0, "kept": 0, "truthWords": 0}
        self.assertEqual(harness.aggregate([row, empty])["lostPerMinute"], 1)
        self.assertIsNone(harness.aggregate([empty])["lostPerMinute"])

    def test_skipping_the_start_leaves_only_the_scored_minutes(self) -> None:
        case = harness.Case("one", "synthetic", Path("mic"), Path("ref"), Path("near"), "dt", 10)
        words = {"words": [{"start": 6, "end": 7, "text": "later"}]}
        samples = np.random.default_rng(1).normal(0, 0.05, 160000).astype("float32")
        with patch.object(harness.cand, "read", return_value=samples):
            row = harness.score_case(case, Path("out"), {"ref": words, "out": words, "near": {}}, None, 5)
        self.assertEqual(harness.aggregate([row])["leakedPerMinute"], 12)


class TimingTests(TestCase):
    def test_both_signs_of_delay_and_no_wraparound(self) -> None:
        speech = np.random.default_rng(1).normal(size=16000)
        echo = check_timing.place(speech, 620)
        measured = check_timing.peak_delay(echo, speech)
        self.assertEqual(measured, 620)
        for target in (-480, 0, 1120):
            placed = check_timing.place(speech, measured - target)
            self.assertEqual(check_timing.peak_delay(echo, placed), target)
            if measured > target:
                self.assertFalse(placed[:measured - target].any())
            else:
                self.assertFalse(placed[measured - target:].any())

    def test_unmeasurable_audio_is_not_a_zero_delay(self) -> None:
        with self.assertRaises(ValueError):
            check_timing.peak_delay(np.zeros(100), np.ones(100))
