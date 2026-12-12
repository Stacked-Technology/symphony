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
