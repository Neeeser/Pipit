import json
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase
from unittest.mock import MagicMock, patch

import numpy as np

import aecmos
import candidates
import check_timing
import harness
import metrics


class ScorerSetupTests(TestCase):
    def test_aecmos_extracts_features_without_downloading_weights(self) -> None:
        with patch("onnxruntime.InferenceSession"):
            scorer = aecmos.AECMOS()
        features = scorer._mel(np.zeros(16000, dtype=np.float32))
        self.assertEqual(features.shape[1], 160)
        self.assertTrue(np.isfinite(features).all())

    def test_dtln_finishes_the_last_partial_block(self) -> None:
        with patch("onnxruntime.InferenceSession", side_effect=[MagicMock(), MagicMock()]):
            network = candidates.DTLN(128)
        network.names1 = network.names2 = ["input", "state", "reference"]
        network.model1.run.return_value = (np.ones((1, 1, 257)), None)
        network.model2.run.return_value = (np.ones((1, 1, 512)), None)
        signal = np.ones(network.HOP + 1, dtype=np.float32)
        output = network.process(signal, signal)
        self.assertEqual(len(output), len(signal))
        self.assertEqual(output[-1], 2)

    def test_dtln_loads_each_network_once_across_clips(self) -> None:
        with (
            patch.dict(candidates._dtln_cache, clear=True),
            patch.object(candidates, "DTLN") as load,
            patch.object(candidates, "read"),
            patch.object(candidates, "write"),
        ):
            run = candidates.dtln(512)
            for name in ("first", "second"):
                run(Path(name), Path("reference"), Path("output"))
            load.assert_called_once_with(512)


class SpeechPreservationTests(TestCase):
    def test_muting_a_speaker_cannot_receive_a_perfect_score(self) -> None:
        speech = np.sin(np.arange(16000) * 0.02)
        with self.assertRaisesRegex(ValueError, "silent"):
            metrics.si_sdr_db(np.zeros_like(speech), speech)
        self.assertTrue(np.isfinite(metrics.si_sdr_db(speech + 0.05 * np.cos(np.arange(16000)), speech)))
        self.assertTrue(np.isnan(metrics.si_sdr_db(speech, np.zeros_like(speech))))


class RealCasesTests(TestCase):
    def test_missing_synthetic_audio_cannot_silently_reduce_the_suite(self) -> None:
        with TemporaryDirectory() as folder, patch.object(harness, "CACHE", Path(folder)):
            (Path(folder) / "synthetic_rows.json").write_text('[{"fileid": 1}]')
            with self.assertRaisesRegex(FileNotFoundError, "nearend_mic_fileid_1.wav"):
                harness.synthetic_cases(None)

    def test_a_missing_device_is_still_in_the_download_listing(self) -> None:
        with TemporaryDirectory() as folder, patch.object(harness, "CACHE", Path(folder)):
            (Path(folder) / "blind_clean_listing.txt").write_text("device_doubletalk_lpb.wav")
            with self.assertRaisesRegex(FileNotFoundError, "device_farend_singletalk_mic.wav"):
                harness.real_cases(None)

    def test_missing_device_track_cannot_silently_reduce_the_suite(self) -> None:
        with TemporaryDirectory() as folder, patch.object(harness, "CACHE", Path(folder)):
            mic = Path(folder) / "real/clean/device_farend_singletalk_mic.wav"
            mic.parent.mkdir(parents=True)
            mic.touch()
            with self.assertRaisesRegex(FileNotFoundError, "device_farend_singletalk_lpb.wav"):
                harness.real_cases(None)

    def test_a_short_output_cannot_hide_the_microphone_tail(self) -> None:
        with TemporaryDirectory() as folder:
            mic = Path(folder) / "mic.wav"
            out = Path(folder) / "short.wav"
            candidates.write(mic, np.ones(16000) * 0.1)
            candidates.write(out, np.ones(8000) * 0.1)
            case = harness.Case("clip", "real", mic, mic, None, "st", 1)
            with self.assertRaisesRegex(ValueError, "8000.*16000"):
                harness.score_case(case, out, {str(mic): {}, str(out): {}}, None)

    def test_reference_ends_at_the_microphone_boundary(self) -> None:
        with TemporaryDirectory() as folder:
            root = Path(folder)
            mic = root / "mic.wav"
            candidates.write(mic, np.ones(10) * 0.25)
            for size in (6, 10, 12):
                ref = root / f"ref-{size}.wav"
                harness.sf.write(ref, np.ones(size) * 0.5, harness.RATE, subtype="PCM_16")
                case = harness.Case("device", "real", mic, ref, None, "dt", 10 / harness.RATE)
                prepared = harness.match_reference_length(case, root / "input")
                expected = np.zeros(10)
                expected[:size] = 0.5
                np.testing.assert_array_equal(candidates.read(prepared.ref), expected)
                self.assertEqual(prepared.mic, mic)
                self.assertEqual(harness.sf.info(ref).frames, size)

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
    def test_switching_recognizers_cannot_reuse_another_engines_words(self) -> None:
        with TemporaryDirectory() as folder:
            root = Path(folder).resolve()
            audio = root / "input.wav"
            audio.write_bytes(b"same audio")
            binary = root / "eval"
            binary.write_bytes(b"same binary")

            def transcribe(command, **kwargs):
                engine = command[command.index("--engine") + 1]
                output = Path(command[command.index("--json") + 1])
                output.write_text(json.dumps([{"file": str(audio), "engine": engine}]))

            with (
                patch.object(candidates, "PIPIT_EVAL", binary),
                patch.object(harness.subprocess, "run", side_effect=transcribe) as run,
            ):
                for engine in ("parakeet", "cohere-2", "parakeet"):
                    records = harness.transcribe([audio], root, "candidate", engine)
                    self.assertEqual(records[str(audio)]["engine"], engine)
                self.assertEqual(run.call_count, 2)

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
