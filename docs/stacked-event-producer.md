# Optional private Stacked lifecycle event producer

Source-only; no live configuration or worker restart is part of this change.
The independent application-level relay is absent by default. Once the private
HTTPS gateway and secure configuration are approved, set application config
`:symphony_elixir, :stacked_events` to a keyword list of `url` (exact HTTPS
`/ingest/symphony`), `secret` (injected securely, never committed), and `spool`
(dedicated absolute private persistent directory). Do not use shared directories.

The orchestrator publishes only the normal end of a worker invocation (which
may be followed by continued work for the issue), actual operator block, or
full-to-available transition. It does not publish raw Codex events, logs,
messages, workspace paths, source, URLs, or polling heartbeats. Stable hashed
worker start identity and event type form the gateway dedupe ID. The independent
GenServer atomically spools before transport, signs the exact body with a fresh
Unix timestamp, retries on a bounded timer, and removes only after HTTP 2xx.
Worker callbacks send asynchronously; transport failure does not block or restart
workers. A crash before the async message reaches the persistent spool or a disk
write failure can lose an event; this is not a complete replacement for the
current supervisory process. Retain current supervisor until end-to-end proof.

The relay sends no event with invalid issue ID or missing lifecycle start.
Secure config and spool access are activation prerequisites, not new permissions.
No credentials are included in the payload or written to the spool.
