#!/usr/bin/env python3
"""Export measured Symphony worker time by issue from one local queue."""
import argparse
import csv
from datetime import date, datetime, timezone
import json
from pathlib import Path
import sys


def spreadsheet_text(value):
    """Keep tracker-controlled values from becoming spreadsheet formulas."""
    value = value or ""
    if value.lstrip()[:1] in ("=", "+", "-", "@") or value[:1] in ("\t", "\r", "\n"):
        return "'" + value
    return value


def summarize(directory, start, through):
    rows = {}
    seen = set()
    for path in sorted(directory.glob("*.json")):
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
            if data["schema_version"] != 1:
                raise ValueError("unsupported work-time receipt version")
            end = datetime.fromisoformat(data["ended_at"])
            if end.utcoffset() is None:
                raise ValueError("end timestamp has no timezone")
            day = end.astimezone(timezone.utc).date()
            ids = tuple(data[key] for key in ("thread_id", "turn_id", "issue_id"))
            milliseconds = data["active_ms"]
            if not all(isinstance(item, str) and item for item in ids):
                raise ValueError("missing thread, turn, or issue ID")
            if type(milliseconds) is not int or milliseconds < 0:
                raise ValueError("invalid active_ms")
            for key in ("issue_identifier", "issue_title"):
                if data.get(key) is not None and not isinstance(data[key], str):
                    raise ValueError(f"invalid {key}")
            if data["outcome"] not in ("completed", "failed", "cancelled", "approval_required"):
                raise ValueError("unknown outcome")
            turn = ids[:2]
            if turn in seen:
                raise ValueError("duplicate turn")
            seen.add(turn)
        except (OSError, ValueError, KeyError, TypeError) as exc:
            raise ValueError(f"{path.name}: {exc}") from exc

        if (start is not None and day < start) or (through is not None and day > through):
            continue
        row = rows.setdefault(ids[2], {"milliseconds": 0, "turns": 0, "non_completed": 0})
        if "latest" not in row or end >= row["latest"]:
            row.update(latest=end, key=data.get("issue_identifier"), title=data.get("issue_title"))
        row["milliseconds"] += milliseconds
        row["turns"] += 1
        row["non_completed"] += data["outcome"] != "completed"
    return rows


def iso_date(value):
    try:
        day = date.fromisoformat(value)
        if day.isoformat() == value:
            return day
    except ValueError:
        pass
    raise argparse.ArgumentTypeError("use YYYY-MM-DD")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log_dir", type=Path, help="the queue's work_time_log_dir")
    parser.add_argument("--from", dest="start", type=iso_date, help="first UTC completion day, inclusive")
    parser.add_argument("--through", type=iso_date, help="last UTC completion day, inclusive")
    args = parser.parse_args()
    directory = args.log_dir.expanduser()
    if not directory.is_dir():
        parser.error("log_dir is not a directory")
    if args.start is not None and args.through is not None and args.start > args.through:
        parser.error("--from cannot be after --through")
    try:
        rows = summarize(directory, args.start, args.through)
    except (OSError, ValueError) as exc:
        parser.error(str(exc))
    writer = csv.writer(sys.stdout)
    writer.writerow(["issue_id", "task", "title", "measured_agent_hours", "active_ms", "turns", "non_completed_turns"])
    for issue_id, data in sorted(rows.items(), key=lambda item: (item[1]["key"] or "", item[0])):
        ms = data["milliseconds"]
        writer.writerow([
            spreadsheet_text(issue_id), spreadsheet_text(data["key"]), spreadsheet_text(data["title"]),
            f"{ms / 3_600_000:.6f}", ms, data["turns"], data["non_completed"],
        ])


if __name__ == "__main__":
    main()
