# Symphony

Symphony turns project work into isolated, autonomous implementation runs, allowing teams to manage
work instead of supervising coding agents.

[![Symphony demo video preview](.github/media/symphony-demo-poster.jpg)](https://player.vimeo.com/video/1186371009?h=5626e4b899)

_In this [demo video](https://player.vimeo.com/video/1186371009?h=5626e4b899), Symphony monitors a Linear board for work and spawns agents to handle the tasks. The agents complete the tasks and provide proof of work: CI status, PR review feedback, complexity analysis, and walkthrough videos. When accepted, the agents land the PR safely. Engineers do not need to supervise Codex; they can manage the work at a higher level._

> [!WARNING]
> Symphony is a low-key engineering preview for testing in trusted environments.

## Stacked Technology fork: agent-native delivery

This public fork keeps upstream Symphony’s Elixir reference implementation and its
existing workflow. Upstream coordinates isolated coding-agent runs and can take
individual tasks through pull requests. This fork coordinates delivery across completed changes. It prepares
independent candidates, validates exact revisions, and publishes through a
protected pull request.

The batch executor has been tested in a
[synthetic release PR](https://github.com/Stacked-Technology/symphony-delivery-fixture/pull/1).
Delivery defaults to traditional PRs. Batch PR and local-first modes are opt-in;
a trusted caller selects commits and invokes the batch executor. The GitHub
publisher requires a trusted transport, a scoped identity, and a ref guard.
See the [architecture and roadmap](docs/agent-native-delivery.md) for workflow
examples and the publisher proof procedure.

Trusted operators can [prepare independent batches](docs/batch-queue.md),
[report approval decisions](tools/DECISION_DELIVERY.md) and opt into
[periodic protected releases](tools/RELEASE_SCHEDULE.md). The operator owns
provider access and policy. Scheduling starts disabled.

## Running Symphony

### Requirements

Symphony works best in codebases that have adopted
[harness engineering](https://openai.com/index/harness-engineering/). Symphony is the next step --
moving from managing coding agents to managing work that needs to get done.

### Option 1. Make your own

Tell your favorite coding agent to build Symphony in a programming language of your choice:

> Implement Symphony according to the following spec:
> https://github.com/openai/symphony/blob/main/SPEC.md

### Option 2. Use our experimental reference implementation

Check out [elixir/README.md](elixir/README.md) for instructions on how to set up your environment
and run the Elixir-based Symphony implementation. You can also ask your favorite coding agent to
help with the setup:

> Set up Symphony for my repository based on
> https://github.com/openai/symphony/blob/main/elixir/README.md

---

## License

This project is licensed under the [Apache License 2.0](LICENSE).

On Linear, Symphony can also opt into archiving completed and canceled issues
after a configurable delay. This preserves issue history and is off by default.
See [the Elixir setup guide](elixir/README.md#optional-linear-issue-archiving).

Opt-in [durable operator blockers](elixir/README.md#durable-operator-blockers)
let workers hand off human-only work without occupying a worker slot.

Queues can opt in to [per-issue Codex turn timing](elixir/README.md#optional-active-worker-time-receipts) without changing how workers are scheduled.

The [queue policy adapter](docs/queue-policy.md) covers worker leases, independent delivery, and issue-level evidence.
