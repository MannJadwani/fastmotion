"""A single failed export must exclude that method from a benchmark."""
import importlib.util
from pathlib import Path
import unittest


path = Path(__file__).resolve().parents[1] / "tools/bench-camera.py"
spec = importlib.util.spec_from_file_location("bench_camera", path)
bench = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bench)


class CameraBenchmarkTests(unittest.TestCase):
    def test_only_complete_passing_methods_rank(self):
        runs = []
        for i in range(3):
            runs.extend([
                dict(method="remotion", workers=6, wall_seconds=[10, 9, 11][i]),
                dict(method="preload", workers=6, wall_seconds=[6, 4, 8][i], passed=True),
                dict(method="preload", workers=8, wall_seconds=3, passed=i != 1),
                dict(method="stream", workers=6, wall_seconds=2),
                dict(method="match", workers=6, wall_seconds=1, passed=False, error="Export failed"),
            ])
        runs.append(dict(method="stream-fast", workers=8, wall_seconds=1, passed=True))
        self.assertEqual(bench.rank(runs, 3), [
            dict(method="preload", workers=6, median_seconds=6),
            dict(method="remotion", workers=6, median_seconds=10),
        ])

    def test_the_reference_can_win(self):
        runs = [
            dict(method="match-fast", workers=6, wall_seconds=5, passed=True),
            dict(method="remotion", workers=6, wall_seconds=4),
            dict(method="stream", workers=6, wall_seconds=3, passed=False),
        ]
        self.assertEqual([r["method"] for r in bench.rank(runs, 1)], ["remotion", "match-fast"])


if __name__ == "__main__":
    unittest.main()
