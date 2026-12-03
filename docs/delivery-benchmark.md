# Compare delivery modes using measured receipts

Run the read-only analyzer with Python 3. It reads a local file, writes JSON to
standard output, and makes no network requests:

```sh
python3 tools/delivery_benchmark.py /path/to/receipts.json > /path/to/report.json
python3 -m unittest discover -s tools -p test_delivery_benchmark.py
```

Keep private receipt files and unsanitized reports outside the public fork.
Mode or cost claims must come from measured receipts, not the test inputs.

## Receipt contract

Supply a JSON object with `"schema_version": 1` and one `receipts` array.
Each receipt describes one execution of a cohort in one of these modes:

- `traditional_pr`
- `admission_controlled_pr`
- `batch_pr`
- `local_first`
- `local_first_incremental_distributed_cache`

A receipt includes a stable `cohort` label and a stable `workload` label or
digest. Use the same cohort label only for variants intended to be compared.
Use the workload label to bind equivalent repository revisions, input task
scope, validation/deploy policy, test selection boundaries, cost accounting
and other evaluation conditions. Do not reuse a workload label when those
conditions differ materially.

`window_start` and exclusive `window_end` are ISO 8601 timestamps with
offsets. Include elapsed integration, queueing and idle time inside the
observation window where the comparison protocol defines them. Do not cut
a losing run short in one mode while counting full runs in another.

A receipt can carry these complete ledgers:

| Ledger | Fields for each record |
| --- | --- |
| `tasks` | Stable `id`, explicit `delivered_at` (timestamp inside the window or `null` for known not delivered), and nullable `integration_seconds` (time from eligible changeset submission to its verified integration for delivered tasks). Include every eligible task in the fixed roster, not just successes. |
| `work` | Stable execution `id`, optional `stage`, nullable `compute_seconds`, nullable `queue_wait_seconds`, nullable integer `cost_usd_micros`, and nullable boolean `duplicate` and `stale`. Use verified charged cost or a documented measured cost model, and use zero only when justified. Include failed, canceled, superseded and duplicate executions when they consumed work. |

IDs are unique within each ledger per mode, across cohorts, and should
identify actual work, not its input fingerprint. Capture reruns as distinct
work executions and mark the known redundant ones `duplicate`. Mark known
work invalidated by superseded inputs `stale`. The flags are independent
and their counts must not be added to infer a non-overlapping total.
Optional stage names are `runner_startup`, `dependency_install`,
`compilation`, `testing`, `image_build`, `artifact_transfer` and
`deployment`. If splitting one job into stage records, partition its compute
and cost rather than repeating the totals. Do not duplicate a job's queue
observation across stages; for per-execution queue or duplicate statistics,
supply the execution ledger at a consistent granularity in all modes.

Use `null` or omit a ledger when coverage is unknown or incomplete. Use
`[]` only when a complete ledger contains zero records. Null numeric and
boolean values indicate missing evidence, not zero.

## Interpretation

The report gives each mode's totals, including the union of observed wall
clock windows, delivered tasks per hour, compute and cost per delivered task,
integration latency and runner queue wait (median and nearest-rank p95), and
duplicate and stale work counts. Stage totals are shown only when every row
has a stage. Totals and quantiles with missing observations are null; the
metric objects retain observed and expected counts to distinguish coverage
from zero activity. A headline per-task rate is null when its measured
numerator isn't available or when zero tasks were delivered.

Each mode is also compared directly with traditional PR delivery using only
cohorts with the same workload label and complete, identical task-ID rosters.
Each comparison shows exclusions and both matched summaries; headline
deltas are variant minus baseline. Matching here checks the supplied metadata,
not whether it was measured correctly. Cohorts are not causal proof or
evidence of a 90% reduction in redundant computation. Inspect underlying
conditions, population, coverage and sample sizes before quoting results.

This slice does not collect production receipts or evaluate cache-hit rates,
merge conflicts, regressions, deployment frequency, or adoption effort.
