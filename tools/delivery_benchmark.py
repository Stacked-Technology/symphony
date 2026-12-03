"""Summarize repository-independent Symphony delivery benchmark receipts."""

import argparse
from collections import defaultdict
from datetime import datetime, timezone
import json
import math
from pathlib import Path
from statistics import median


MODES = (
    "traditional_pr",
    "admission_controlled_pr",
    "batch_pr",
    "local_first",
    "local_first_incremental_distributed_cache",
)
STAGES = (
    "runner_startup",
    "dependency_install",
    "compilation",
    "testing",
    "image_build",
    "artifact_transfer",
    "deployment",
)


def _check(condition, location, expectation):
    if not condition:
        raise ValueError(f"{location}: expected {expectation}")


def _text(value, location):
    _check(isinstance(value, str) and value.strip() == value and value != "", location, "a nonempty string")
    return value


def _time(value, location):
    _check(isinstance(value, str), location, "an ISO 8601 timestamp with an offset")
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        raise ValueError(f"{location}: expected an ISO 8601 timestamp with an offset") from None
    _check(parsed.utcoffset() is not None, location, "an ISO 8601 timestamp with an offset")
    return parsed.astimezone(timezone.utc)


def _nullable_list(value, location):
    if value is None:
        return None
    _check(isinstance(value, list), location, "a list or null")
    return value


def _nonnegative(value, location, integer=False):
    if value is None:
        return None
    valid_type = type(value) is int or (not integer and type(value) is float)
    _check(valid_type and value >= 0 and (type(value) is int or math.isfinite(value)), location, "a finite nonnegative number or null")
    return value


def _boolean(value, location):
    _check(value is None or type(value) is bool, location, "a boolean or null")
    return value


def _records(value, kind, location, start, end):
    values = _nullable_list(value, location)
    if values is None:
        return None
    results, seen = [], set()
    for i, item in enumerate(values):
        where = f"{location}[{i}]"
        _check(isinstance(item, dict), where, "an object")
        ident = _text(item.get("id"), f"{where}.id")
        _check(ident not in seen, f"{where}.id", "an id unique within the receipt")
        seen.add(ident)
        row = {"id": ident}
        if kind == "task":
            finished = item.get("delivered_at")
            # A missing delivery field must not silently mean non-delivery.
            _check("delivered_at" in item, where, "an explicit delivered_at timestamp or null")
            delivered = _time(finished, f"{where}.delivered_at") if finished is not None else None
            if delivered is not None:
                _check(start <= delivered < end, f"{where}.delivered_at", "a timestamp in the receipt window")
            row["delivered"] = delivered is not None
            elapsed = _nonnegative(item.get("integration_seconds"), f"{where}.integration_seconds")
            _check(elapsed is None or row["delivered"], where, "integration latency only for a delivered task")
            row["integration_seconds"] = elapsed
        else:
            stage = item.get("stage")
            _check(stage is None or stage in STAGES, f"{where}.stage", "a known stage or null")
            row["stage"] = stage
            for field in ("compute_seconds", "queue_wait_seconds", "cost_usd_micros"):
                row[field] = _nonnegative(item.get(field), f"{where}.{field}", integer=field == "cost_usd_micros")
            for field in ("duplicate", "stale"):
                row[field] = _boolean(item.get(field), f"{where}.{field}")
        results.append(row)
    return results


def _parse(source):
    _check(isinstance(source, dict) and type(source.get("schema_version")) is int and source["schema_version"] == 1,
           "input", "schema_version 1")
    values = source.get("receipts")
    _check(isinstance(values, list), "receipts", "a list")
    modes = defaultdict(dict)
    seen = defaultdict(set)
    for i, value in enumerate(values):
        where = f"receipts[{i}]"
        _check(isinstance(value, dict), where, "an object")
        mode = value.get("mode")
        _check(mode in MODES, f"{where}.mode", "one of the five documented modes")
        cohort = _text(value.get("cohort"), f"{where}.cohort")
        workload = _text(value.get("workload"), f"{where}.workload")
        _check(cohort not in modes[mode], f"{where}.cohort", "one receipt per mode and cohort")
        start = _time(value.get("window_start"), f"{where}.window_start")
        end = _time(value.get("window_end"), f"{where}.window_end")
        _check(start < end, where, "a positive measurement window")
        receipt = {
            "workload": workload,
            "start": start,
            "end": end,
            "tasks": _records(value.get("tasks"), "task", f"{where}.tasks", start, end),
            "work": _records(value.get("work"), "work", f"{where}.work", start, end),
        }
        for field in ("tasks", "work"):
            for item in receipt[field] or []:
                identity = (mode, field, item["id"])
                _check(identity not in seen[mode], f"{where}.{field}", "ids unique across cohorts of one mode")
                seen[mode].add(identity)
        modes[mode][cohort] = receipt
    return modes


def _metric(value, observed, expected):
    return {
        "value": value if expected is not None and observed == expected else None,
        "observed": observed,
        "expected": expected,
    }


def _observations(rows, key):
    if rows is None:
        return [], None
    return [row[key] for row in rows if row[key] is not None], len(rows)


def _sum_metric(rows, key, divisor=1):
    values, expected = _observations(rows, key)
    total = sum(values)
    return _metric(total if divisor == 1 else total / divisor, len(values), expected)


def _distribution(rows, key):
    values, expected = _observations(rows, key)
    if values:
        values.sort()
        center = median(values)
        p95 = values[math.ceil(0.95 * len(values)) - 1]
    else:
        center = p95 = None
    return {
        "median": _metric(center, len(values), expected),
        "p95": _metric(p95, len(values), expected),
    }


def _flatten(receipts, field):
    if not receipts or any(receipt[field] is None for receipt in receipts):
        return None
    return [row for receipt in receipts for row in receipt[field]]


def _exposure(receipts):
    # The performer may run cohorts concurrently. Count the union of intervals.
    total = 0.0
    last = None
    for start, end in sorted((r["start"], r["end"]) for r in receipts):
        if last is not None:
            start = max(start, last)
        if start < end:
            total += (end - start).total_seconds()
            last = end
    return total


def _rate(numerator, delivered):
    return numerator / delivered if numerator is not None and delivered else None


def _summarize(receipts):
    tasks = _flatten(receipts, "tasks")
    work = _flatten(receipts, "work")
    deliveries = [task for task in tasks if task["delivered"]] if tasks is not None else None
    completed = len(deliveries) if deliveries is not None else None
    exposure_hours = _exposure(receipts) / 3600
    compute = _sum_metric(work, "compute_seconds", 60)
    cost = _sum_metric(work, "cost_usd_micros", 1_000_000)
    by_stage = None
    if work is not None and all(item["stage"] is not None for item in work):
        by_stage = {
            stage: _sum_metric([item for item in work if item["stage"] == stage], "compute_seconds", 60)
            for stage in STAGES
        }
    return {
        "cohorts": len(receipts),
        "task_receipts": sum(receipt["tasks"] is not None for receipt in receipts),
        "work_receipts": sum(receipt["work"] is not None for receipt in receipts),
        "observed_hours": exposure_hours or None,
        "delivered_tasks": completed,
        "delivered_tasks_per_hour": completed / exposure_hours if completed is not None and exposure_hours else None,
        "compute_minutes": compute,
        "cost_usd": cost,
        "compute_minutes_per_delivered_task": _rate(compute["value"], completed),
        "cost_usd_per_delivered_task": _rate(cost["value"], completed),
        "integration_seconds": _distribution(deliveries, "integration_seconds"),
        "runner_queue_wait_seconds": _distribution(work, "queue_wait_seconds"),
        "duplicate_executions": _sum_metric(work, "duplicate"),
        "stale_executions": _sum_metric(work, "stale"),
        "stage_compute_minutes": by_stage,
    }


def _tasks(receipt):
    tasks = receipt["tasks"]
    return {task["id"] for task in tasks} if tasks is not None else None


def _compare(baseline, variant):
    matched, excluded = [], {}
    for name in sorted(baseline.keys() | variant.keys()):
        base, compare = baseline.get(name), variant.get(name)
        if base is None or compare is None:
            excluded[name] = "missing_mode_receipt"
        elif base["workload"] != compare["workload"]:
            excluded[name] = "workload_mismatch"
        elif _tasks(base) is None or _tasks(compare) is None:
            excluded[name] = "missing_task_roster"
        elif _tasks(base) != _tasks(compare):
            excluded[name] = "task_roster_mismatch"
        else:
            matched.append(name)
    first = _summarize([baseline[name] for name in matched])
    second = _summarize([variant[name] for name in matched])
    keys = ("delivered_tasks_per_hour", "compute_minutes_per_delivered_task", "cost_usd_per_delivered_task")
    delta = {
        key: second[key] - first[key] if first[key] is not None and second[key] is not None else None
        for key in keys
    }
    return {"matched_cohorts": matched, "excluded_cohorts": excluded, "baseline": first, "variant": second, "delta": delta}


def analyze(source):
    """Aggregate input without treating incomplete or nonmatching evidence as zero."""
    modes = _parse(source)
    baseline = modes[MODES[0]]
    return {
        "schema_version": 1,
        "baseline_mode": MODES[0],
        "by_mode": {mode: _summarize(list(modes[mode].values())) for mode in MODES},
        "matched_vs_traditional_pr": {mode: _compare(baseline, modes[mode]) for mode in MODES[1:]},
    }


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("receipts", type=Path, help="path to a local schema-version-1 JSON receipt file")
    args = parser.parse_args(argv)
    try:
        report = analyze(json.loads(args.receipts.read_text(encoding="utf-8")))
        rendered = json.dumps(report, indent=2, allow_nan=False)
    except (OSError, OverflowError, ValueError) as error:
        parser.exit(2, f"delivery benchmark: {error}\n")
    print(rendered)


if __name__ == "__main__":
    main()
