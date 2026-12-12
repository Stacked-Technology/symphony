# Decision delivery

Use [decision_delivery.py](decision_delivery.py) from a trusted coordinator
under a private, exclusive lock. The public helper makes no provider calls of
its own. It cannot authorize a change, clear a hold or advance a release.

- Bind the target to the canonical task ID, owner and any immutable account
  references. Use an authenticated, fresh task read and a server-enforced
  compare-and-set on the original version for every update.
- Supply the exact candidate and SHA-256 digest of the decision. Recheck
  that the decision is unresolved and the PR, run, ownership and revisions
  still match before each write. Generate a single question using trusted
  templates and validated identifiers. Never forward logs or provider text.
- Store each returned journal by key outside the workspace. Atomically persist
  and sync it before returning from the save callback. Missing and corrupt
  records must be distinguished. Store no task text or credentials.
- Delivery requires an open task and exact line readback at a newer version.
  An existing line or an independently verified equivalent question is
  already covered. A full checkpoint is preserved unchanged.
- Retry at most twice, after one and five minutes. An uncertain write can
  only replay the same payload against the same version. A concurrent edit
  without a visible receipt requires reconciliation. Never truncate the
  checkpoint, undo another person's edit or send an unrelated decision.

## When the owner makes space

The first full read records the task version in `full_version`. After
three probes the helper stops fetching the task. Pass an independently
authenticated, fresh task as `owner_observation` to `deliver` or
`workflow_owner` to check for room. A zero-argument callback can supply
the same observation lazily. It runs only for a parked full checkpoint
with no write reservation. Share a paced task read across the scan, and
return `None` between reads. The helper keeps the hold if the read fails.

An existing exact line is covered without a write. Otherwise the owner,
open task and immutable references must still match. A legacy full record
without a version first establishes a baseline. Delivery can resume only
on a strictly newer version with room for the entire checkpoint, separator
and question in UTF-16 code units. A newer full version advances the
baseline. The coordinator must still verify the candidate immediately
before the atomic update.

Capacity probes spend no write attempts. The first write reserves its
exact version and payload digest before the callback runs. No later
observation resets that reservation or the three-attempt bound. After a
crash during the final attempt, only one last readback is allowed.

Run python3 -B -m unittest discover -s tools -p test_decision_delivery.py.
