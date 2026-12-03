import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest

from delivery_benchmark import MODES, analyze


def receipt(mode, cohort="set-a", *, workload="repo-a-v1", tasks=None, work=None, start="08:00", end="09:00"):
    return {
        "mode": mode,
        "cohort": cohort,
        "workload": workload,
        "window_start": f"2026-01-01T{start}:00Z",
        "window_end": f"2026-01-01T{end}:00Z",
        "tasks": tasks,
        "work": work,
    }


def task(ident, integration=600, delivered=True):
    return {
        "id": ident,
        "delivered_at": "2026-01-01T08:45:00Z" if delivered else None,
        "integration_seconds": integration if delivered else None,
    }


def job(ident, compute=60, queue=10, cost=500_000, duplicate=False, stale=False, stage="testing"):
    return {
        "id": ident,
        "compute_seconds": compute,
        "queue_wait_seconds": queue,
        "cost_usd_micros": cost,
        "duplicate": duplicate,
        "stale": stale,
        "stage": stage,
    }


def evaluate(*receipts):
    return analyze({"schema_version": 1, "receipts": list(receipts)})


class DeliveryBenchmarkTest(unittest.TestCase):
    def test_reports_matched_improvement_without_inventing_excluded_observations(self):
        base_roster = [task("a", 300), task("b", 900)]
        variant_roster = [task("b", 180), task("a", delivered=False)]
        baseline = receipt(MODES[0], tasks=base_roster,
                           work=[job("j1", 360, 30), job("j2", 60, 70, duplicate=True, stale=True)])
        variant = receipt(MODES[2], tasks=variant_roster, work=[job("j3", 60, 1)], end="10:00")
        result = evaluate(baseline, variant, receipt(MODES[0], "unmatched"))
        compare = result["matched_vs_traditional_pr"][MODES[2]]
        self.assertEqual(compare["matched_cohorts"], ["set-a"])
        self.assertEqual(compare["excluded_cohorts"], {"unmatched": "missing_mode_receipt"})
        self.assertEqual(compare["baseline"]["integration_seconds"]["median"]["value"], 600)
        self.assertEqual(compare["baseline"]["integration_seconds"]["p95"]["value"], 900)
        self.assertEqual(compare["baseline"]["runner_queue_wait_seconds"]["p95"]["value"], 70)
        self.assertEqual(compare["baseline"]["compute_minutes_per_delivered_task"], 3.5)
        self.assertEqual(compare["baseline"]["duplicate_executions"]["value"], 1)
        self.assertEqual(compare["baseline"]["stale_executions"]["value"], 1)
        self.assertEqual(compare["delta"]["compute_minutes_per_delivered_task"], -2.5)
        self.assertEqual(compare["delta"]["cost_usd_per_delivered_task"], 0)
        self.assertEqual(compare["delta"]["delivered_tasks_per_hour"], -1.5)
        self.assertEqual(compare["baseline"]["stage_compute_minutes"]["deployment"]["value"], 0)
        self.assertIsNone(result["by_mode"][MODES[0]]["delivered_tasks"])

    def test_missing_values_and_measured_zero_are_distinct(self):
        jobs = [job("b", compute=None, queue=None, cost=None, stale=None, stage=None)]
        values = evaluate(receipt(MODES[0], tasks=[task("x", integration=None)], work=jobs),
                          receipt(MODES[1], tasks=[], work=[]))["by_mode"]
        unavailable = values[MODES[0]]
        self.assertEqual(unavailable["compute_minutes"], {"observed": 0, "expected": 1, "value": None})
        self.assertIsNone(unavailable["cost_usd_per_delivered_task"])
        self.assertIsNone(unavailable["integration_seconds"]["median"]["value"])
        self.assertIsNone(unavailable["runner_queue_wait_seconds"]["p95"]["value"])
        self.assertIsNone(unavailable["stage_compute_minutes"])
        self.assertEqual(values[MODES[1]]["delivered_tasks_per_hour"], 0)
        self.assertEqual(values[MODES[1]]["compute_minutes"]["value"], 0)
        self.assertIsNone(values[MODES[1]]["compute_minutes_per_delivered_task"])
        self.assertIsNone(values[MODES[3]]["observed_hours"])

    def test_uses_union_of_wall_clock_windows(self):
        result = evaluate(
            receipt(MODES[0], tasks=[task("a")], work=[], start="08:00", end="09:00"),
            receipt(MODES[0], "set-b", tasks=[task("b")], work=[], start="08:30", end="09:30"),
        )["by_mode"][MODES[0]]
        self.assertEqual(result["observed_hours"], 1.5)
        self.assertAlmostEqual(result["delivered_tasks_per_hour"], 2 / 1.5)

    def test_excludes_mismatched_workload_and_task_rosters(self):
        result = evaluate(
            receipt(MODES[0], tasks=[task("a")]),
            receipt(MODES[1], workload="repo-b-v1", tasks=[task("a")]),
            receipt(MODES[2], tasks=[task("b")]),
            receipt(MODES[3], tasks=None),
        )["matched_vs_traditional_pr"]
        for mode, reason in zip(MODES[1:], ("workload_mismatch", "task_roster_mismatch", "missing_task_roster")):
            self.assertEqual(result[mode]["matched_cohorts"], [])
            self.assertEqual(result[mode]["excluded_cohorts"], {"set-a": reason})
            self.assertIsNone(result[mode]["delta"]["delivered_tasks_per_hour"])

    def test_rejects_ambiguous_ids_invalid_time_and_impossible_samples(self):
        original = receipt(MODES[0], tasks=[task("a")], work=[job("b")])
        cases = [
            ([original, original], "one receipt per mode and cohort"),
            ([original, {**original, "cohort": "set-b"}], "ids unique across cohorts"),
            ([{**original, "window_start": "2026-01-01T08:00:00"}], "timestamp with an offset"),
            ([{**original, "window_start": original["window_end"]}], "positive measurement window"),
            ([{**original, "tasks": [task("x"), task("x")]}], "unique within the receipt"),
            ([{**original, "tasks": [{**task("x"), "delivered_at": original["window_end"]}]}], "in the receipt window"),
            ([{**original, "work": [job("b", compute=float("nan"))]}], "finite nonnegative"),
            ([{**original, "work": [job("b", cost=5.1)]}], "finite nonnegative"),
            ([{**original, "work": [job("b", stale=1)]}], "a boolean or null"),
            ([{**original, "work": [job("b", stage="unknown")]}], "a known stage"),
        ]
        for case, error in cases:
            with self.subTest(error=error), self.assertRaisesRegex(ValueError, error):
                evaluate(*case)

    def test_cli_writes_machine_readable_report_and_rejects_invalid_input(self):
        app = Path(__file__).with_name("delivery_benchmark.py")
        with TemporaryDirectory() as tmp:
            path = Path(tmp) / "receipts.json"
            path.write_text(json.dumps({"schema_version": 1, "receipts": []}), encoding="utf-8")
            good = subprocess.run([sys.executable, str(app), str(path)], check=True, capture_output=True, text=True)
            self.assertEqual(tuple(json.loads(good.stdout)["by_mode"]), MODES)
            path.write_text("{}", encoding="utf-8")
            bad = subprocess.run([sys.executable, str(app), str(path)], capture_output=True, text=True)
            self.assertEqual(bad.returncode, 2)
            self.assertIn("schema_version 1", bad.stderr)


if __name__ == "__main__":
    unittest.main()
