import csv
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).with_name("work_time_report.py")


class WorkTimeReportTest(unittest.TestCase):
    def add_receipt(self, directory, name, **fields):
        data = {
            "schema_version": 1, "issue_id": "task-1", "issue_identifier": "DEMO-1",
            "issue_title": "Original title", "thread_id": "thread", "turn_id": name,
            "active_ms": 900_000, "ended_at": "2026-11-02T10:00:00Z",
            "outcome": "completed", "issue_details": {"description": "private client notes"},
        }
        data.update(fields)
        (directory / f"{name}.json").write_text(json.dumps(data), encoding="utf-8")

    def run_export(self, directory, *args):
        return subprocess.run([sys.executable, str(SCRIPT), str(directory), *args], capture_output=True, text=True)

    def test_summary_uses_dates_latest_title_and_includes_failed_work(self):
        with tempfile.TemporaryDirectory() as path:
            directory = Path(path)
            self.add_receipt(directory, "one")
            self.add_receipt(directory, "two", active_ms=1_800_000, ended_at="2026-11-03T10:00:00Z",
                             issue_title="=Do not execute", outcome="failed")
            self.add_receipt(directory, "out", ended_at="2026-11-04T00:00:00Z")
            self.add_receipt(directory, "other", issue_id="task-2", issue_identifier="DEMO-2")
            result = self.run_export(directory, "--from", "2026-11-02", "--through", "2026-11-03")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn("private", result.stdout)
            first, second = csv.DictReader(io.StringIO(result.stdout))
            self.assertEqual(first["title"], "'=Do not execute")
            self.assertEqual(first["measured_agent_hours"], "0.750000")
            self.assertEqual(first["turns"], "2")
            self.assertEqual(first["non_completed_turns"], "1")
            self.assertEqual(second["measured_agent_hours"], "0.250000")

    def test_duplicate_is_an_error_not_a_double_charge(self):
        with tempfile.TemporaryDirectory() as path:
            directory = Path(path)
            self.add_receipt(directory, "one")
            self.add_receipt(directory, "copy", turn_id="one")
            result = self.run_export(directory)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(result.stdout, "")
            self.assertIn("duplicate turn", result.stderr)


if __name__ == "__main__":
    unittest.main()
