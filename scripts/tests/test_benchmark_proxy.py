import importlib.util
import os
import pathlib
import tempfile
import unittest


SCRIPT = pathlib.Path(__file__).resolve().parents[1] / "benchmark-proxy.py"
SPEC = importlib.util.spec_from_file_location("benchmark_proxy", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class BenchmarkMathTests(unittest.TestCase):
    def test_nearest_rank_percentiles_are_deterministic(self) -> None:
        values = [9.0, 1.0, 5.0, 3.0]
        self.assertEqual(MODULE.percentile_nearest_rank(values, 0.5), 3.0)
        self.assertEqual(MODULE.percentile_nearest_rank(values, 0.95), 9.0)

    def test_summary_preserves_raw_samples(self) -> None:
        summary = MODULE.summarize([1.23456, 2.0])
        self.assertEqual(summary["count"], 2)
        self.assertEqual(summary["raw_ms"], [1.235, 2.0])
        self.assertEqual(summary["p95_ms"], 2.0)

    def test_relative_mitmdump_path_is_rejected_before_execution(self) -> None:
        with self.assertRaisesRegex(ValueError, "absolute path"):
            MODULE.validate_mitmdump(pathlib.Path("mitmdump"))

    def test_wrong_mitmdump_version_is_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            executable = pathlib.Path(directory) / "mitmdump"
            executable.write_text("#!/bin/sh\necho 'Mitmproxy: 12.2.2'\n", encoding="utf-8")
            os.chmod(executable, 0o700)
            with self.assertRaisesRegex(ValueError, "12.2.3"):
                MODULE.validate_mitmdump(executable)

    def test_pinned_mitmdump_version_is_accepted(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            executable = pathlib.Path(directory) / "mitmdump"
            executable.write_text("#!/bin/sh\necho 'Mitmproxy: 12.2.3'\n", encoding="utf-8")
            os.chmod(executable, 0o700)
            self.assertEqual(MODULE.validate_mitmdump(executable), executable.resolve())


if __name__ == "__main__":
    unittest.main()
