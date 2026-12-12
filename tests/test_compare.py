"""End-to-end checks for tools/compare.py using synthetic video and audio."""
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class ComparisonTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        folder = ROOT / ".work" / "verify"
        folder.mkdir(parents=True, exist_ok=True)
        cls.tmp = tempfile.TemporaryDirectory(dir=folder)
        cls.addClassCleanup(cls.tmp.cleanup)
        cls.directory = Path(cls.tmp.name)
        cls.reference = cls.clip("reference")

    @classmethod
    def clip(cls, name, *, size="96x54", frames=10, tone=440, rate=48000,
             channels=1, extra=()):
        path = cls.directory / f"{name}.mp4"
        cmd = ["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i",
               f"testsrc2=s={size}:r=10:d={frames/10}"]
        if tone:
            cmd.extend(["-f", "lavfi", "-i", f"sine=f={tone}:r={rate}:d=1",
                        "-ac", str(channels), "-c:a", "aac"])
        subprocess.run([*cmd, "-c:v", "libx264", "-g", "1", "-crf", "0",
                        *extra, str(path)], check=True)
        return path

    def compare(self, candidate, expected_code=1, *extra, reference=None):
        output = self.directory / (candidate.stem + ".json")
        run = subprocess.run(
            [sys.executable, "-B", str(ROOT / "tools" / "compare.py"),
             str(reference or self.reference), str(candidate), "--output",
             str(output), *extra],
            capture_output=True, text=True,
        )
        self.assertEqual(run.returncode, expected_code, run.stderr or run.stdout)
        if expected_code == 2:
            self.assertFalse(output.exists())
            return None
        data = json.loads(output.read_text())
        self.assertEqual(data, json.loads(run.stdout))
        self.assertEqual(data["passed"], expected_code == 0)
        return data

    def test_same_frames_and_samples(self):
        result = self.compare(self.reference, 0, "--check-frames", "0,4,9")
        video = result["video"]
        self.assertEqual(video["frames_compared"], 10)
        self.assertEqual(video["mean_ssim"], 1)
        self.assertEqual(video["psnr_db"], "inf")
        self.assertEqual([s["frame"] for s in video["check_frames"]], [0, 4, 9])
        self.assertEqual(video["max_pts_drift_us"], 0)
        audio = result["audio"][0]
        self.assertEqual(audio["reference"]["samples"], 48000)
        self.assertEqual(audio["difference_rms_dbfs"], "-inf")

    def test_matching_silent_video(self):
        silent = self.clip("silent", tone=None)
        self.assertEqual(self.compare(silent, 0, reference=silent)["audio"], [])

    def test_missing_frame(self):
        result = self.compare(self.clip("short", frames=9))
        self.assertIn("Video frame count differs", str(result["errors"]))

    def test_wrong_dimensions(self):
        result = self.compare(self.clip("wide", size="128x54"))
        self.assertIn("width", str(result["errors"]))

    def test_single_bad_frame(self):
        bad = self.clip("negated", extra=("-vf", "negate=enable='eq(n,4)'"))
        result = self.compare(bad)
        self.assertEqual(result["video"]["worst_ssim"]["frame"], 4)
        self.assertEqual(result["video"]["worst_psnr"]["frame"], 4)

    def test_shifted_presentation_times(self):
        late = self.clip("late", extra=("-output_ts_offset", "0.100"))
        result = self.compare(late)
        self.assertGreaterEqual(result["video"]["max_pts_drift_us"], 99000)
        self.assertEqual(result["video"]["mean_ssim"], 1)

    def test_different_color_metadata(self):
        tagged = self.clip("tagged", extra=("-colorspace", "bt709"))
        result = self.compare(tagged)
        self.assertIn("color_space metadata differs", str(result["errors"]))

    def test_changed_audio_samples(self):
        result = self.compare(self.clip("tone", tone=880))
        self.assertIn("sample level", str(result["errors"]))
        self.assertEqual(result["video"]["mean_ssim"], 1)
        self.assertGreater(result["audio"][0]["difference_rms_dbfs"], -30)

    def test_audio_structure(self):
        for option, expected in [({"tone": None}, "count"),
                                 ({"rate": 44100}, "rate"),
                                 ({"channels": 2}, "channel")]:
            with self.subTest(option=option):
                report = self.compare(self.clip(expected, **option))
                self.assertIn(expected, str(report["errors"]))

    def test_missing_input(self):
        self.compare(self.directory / "missing.mp4", 2)


if __name__ == "__main__":
    unittest.main()
