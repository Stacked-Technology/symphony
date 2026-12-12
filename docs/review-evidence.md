# Independent acceptance

Use [review_evidence](../tools/review_evidence.py) in a trusted adapter after a
protected validation. Keep reviewer credentials, code excerpts and tracker
data outside the checkout. The independent reviewer must evaluate the whole
request, including constraints that cannot be demonstrated by a test.
An inconclusive review stays open.

1. Compute `assessment_key(subject, requirements)` from the repository,
   target, issue ID, claim interval, complete scope digest, base, member,
   tree and minimum required gate. Include every criterion with a stable ID.
2. Extract changed implementation and test lines from that member, and read
   successful individual test results for the admitted revision. Resolve
   duplicate names and skipped cases before constructing the result map.
   Supply only added assertion lines parsed within each named case, keyed by
   the pair of test path and case name. Omit ambiguous test boundaries.
   Supply full added implementation lines separately, keyed by path.
   The trusted adapter binds receipts to the exact run, attempt and test.
3. Independently obtain a verdict on the same challenge. Each criterion
   needs a supplied reason, code and assertion excerpts, and a named test.
   Check the assessment with `acceptance`. Missing evidence, a repeated
   criterion or a weaker gate yields no acceptance.
4. Pass the resulting criteria, evidence and required gate to the existing
   [completion policy](queue-policy.md#completion-evidence) after verifying
   exact membership, tracker interval and merge. Separately verify required
   production and live receipts. Re-read the issue before the transition.

A matching excerpt is a provenance check. The independent review still owns
semantic correctness, including whether the test exercises the requirement.
Never take a reviewer verdict, test receipt or path allowlist from a worker.

## Independent members of one admitted batch

Use the trusted submission ledger to authenticate one arrival per changeset,
in order. Each arrival records the issue identifier, admitted base, member
commit and member tree. Require an unambiguous mapping. Verify any refresh
from the original submission separately and reject quarantined revisions.

Call batch_member with the candidate, arrivals, issue, protected merge commit
and a trusted Git reader. The reader must preserve NUL delimiters, disable
object replacement and external configuration, and raise on errors. The helper
walks the ordered two-parent merge chain and compares every link's paths,
modes and old and new blobs against its member's changes from the admitted
base. Even a clean merge involving a shared test file is ineligible.

Use the returned base, member and member tree for the independent diff.
Include the returned paths as batch_paths and the batch_head, batch_tree
and batch_merge fields in the assessment subject. Bind each passing case to
that same aggregate, exact admission and member. A missing path, changed
blob, ambiguous case or changed attempt leaves the issue open. Recheck the
provider's protected merge, issue scope and claim before any transition.

## Replacement submissions on the same claim

A provider that tracks submissions must include `source_head`, `source_base`
and `completion_binding` together in the assessment subject and each passing
case receipt. Derive the binding from the current private ownership, claim,
submission and repair records with `queue_policy.completion_binding`. A direct
submission matches the admitted member and base. For a refreshed submission,
prove the exact chain from the original head with `verified_refresh` and
match the original base to the recorded arrival before binding any result.

Recheck the records before saving a review and before writing the tracker.
Preserve superseded reviews for audit. A different binding, missing proof
or an older unbound review requires a new independent assessment. Callers
that have no submission ledger may still omit all three fields.
