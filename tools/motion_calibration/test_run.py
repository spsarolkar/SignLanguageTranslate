"""Real command-line checks; no iPad or package environment required."""
import pathlib
import subprocess
import sys
import tempfile
import unittest


SCRIPT = pathlib.Path(__file__).with_name("run.py")


class LauncherTests(unittest.TestCase):
    def invoke(self, *args):
        return subprocess.run([sys.executable, str(SCRIPT), *args], cwd="/tmp",
                              capture_output=True, text=True, timeout=150)

    def test_hand_checked_swift_diagnostics_pass_from_another_directory(self):
        result = self.invoke("--self-test")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_rejects_output_outside_temporary_exports(self):
        result = self.invoke("--output", "/Users/calibration-report.json")
        self.assertNotEqual(result.returncode, 0)

    def test_existing_report_is_preserved(self):
        with tempfile.TemporaryDirectory(dir="/tmp") as folder:
            report = pathlib.Path(folder) / "report.json"
            report.write_bytes(b"previous-results")
            result = self.invoke("--output", str(report))
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(report.read_bytes(), b"previous-results")


if __name__ == "__main__":
    unittest.main()
