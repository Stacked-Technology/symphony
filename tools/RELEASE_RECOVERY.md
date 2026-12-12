# Recovering a protected release

Use [the recovery policy](release_recovery.py) under one exclusive release lock. It grants no authority. Keep the hold, reviewer identity, provider credentials, runner settings and owner receipts in the trusted adapter.

1. Confirm that the release hold is clear, the exact snapshot has owner approval and the current target is included. Before merge, check the PR-specific approval, current review state, branch protection, required checks and the exact tested tree again.
2. Give branch creation, pull request publication and merge distinct journal entries. Bind every entry to the repository, operation, target, base, head, tree and applicable PR number. Read the provider before each step. A partial listing, changed identity, closed PR or unrelated branch requires reconciliation.
3. Pass the entry and exact observation to `step_plan`. Persist a reservation durably **before** calling the provider. A response lost after dispatch requires readback. Seeing no result yet never proves the request was unsent. After 15 minutes without confirmation, request a decision and keep the record.
4. Only mark a request unsent when the adapter proves it never dispatched, for example if a child process could not start. Wait at least 60 seconds and then 300 seconds for the two allowed retries. Recheck every gate before dispatch. Keep observation failures and budgets isolated by release.
5. Confirm a successful merge from its exact pull request, ordered parents and tree. Keep deployment observation separate. Never infer deployment approval or retry authority from release evidence.

Run the fixtures with `python3 -B -m unittest discover -s tools -p test_release_recovery.py`.
