import json
from pathlib import Path
from subprocess import CalledProcessError, TimeoutExpired
from tempfile import TemporaryDirectory
from threading import Barrier
import unittest

import batch_queue as queue


def plan(n, *paths, **flags):
    return [dict(id=f"T-{n}", commit=f"{n:040x}", paths=list(paths), dependencies=[], **flags)]


class QueueTest(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        self.base = "a" * 40
        self.calls = []
        self.first = plan(1, "alpha")
        self.next = plan(2, "beta")
        self.options = dict(repository="owner/repo", target="review", base=self.base,
                            validator="v1", now=1000, plans=[self.first, self.next],
                            reserved=[], current_base=lambda: self.base, prepare=self.prepare)

    def prepare(self, base, items):
        self.calls.append(items[0]["id"])
        return dict(base=base, changesets=[row["commit"] for row in items], tree="e" * 40)

    def tick(self, **overrides):
        return queue.advance(self.root, **{**self.options, **overrides})

    def test_concurrent_failure_independent_pass_overlap_and_landing(self):
        rendezvous = Barrier(2, timeout=3)

        def prepare(base, items):
            rendezvous.wait()
            proof = self.prepare(base, items)
            return proof if items == self.next else None

        plans = [self.first, plan(3, "alpha/nested"), self.next]
        result = self.tick(prepare=prepare, plans=plans)
        self.assertEqual(["failed", "overlap", "passed"], [r["state"] for r in result["rows"]])
        self.assertEqual(self.next, result["selected"])
        self.assertEqual(self.next, self.tick(plans=plans)["selected"])
        self.assertCountEqual(["T-1", "T-2"], self.calls)
        self.base = "b" * 40
        self.assertEqual([], self.tick(plans=plans)["selected"])
        self.assertEqual(self.first, self.tick(base=self.base, plans=plans)["selected"])
        self.assertEqual(4, len(self.calls))

    def test_reversed_path_overlap_and_transitive_holds(self):
        early = plan(1, "file/child", hold="approval")
        middle = plan(2, "file", "elsewhere")
        late = plan(3, "elsewhere")
        output = self.tick(plans=[early, middle, late, plan(4, "file2")])
        self.assertEqual(["held", "overlap", "overlap", "passed"], [r["state"] for r in output["rows"]])
        self.assertEqual(["T-4"], self.calls)

    def test_reserved_file_and_directory_conflicts_in_both_directions(self):
        parked = [plan(10, "pkg/util/leaf.py"), plan(11, "docs")]
        work = [plan(1, "pkg/util"), plan(2, "docs/guide"), plan(3, "pkg/utils")]
        result = self.tick(reserved=parked, plans=work)
        self.assertEqual(["overlap", "overlap", "passed"], [r["state"] for r in result["rows"]])
        self.assertEqual(work[2], result["selected"])
        self.assertEqual(["T-3"], self.calls)

    def test_corrupt_receipt_skips_only_its_owner(self):
        record = self.tick()["rows"][0]
        (self.root / (record["key"] + ".json")).write_text('{"state":"passed"}')
        observed = self.tick()
        self.assertEqual("unverified", observed["rows"][0]["state"])
        self.assertEqual(self.next, observed["selected"])

    def test_unavailable_input_reserves_paths_and_resources_only_with_full_proof(self):
        item = dict(self.first[0], base=self.base, tree="4" * 40, resources=["schema"])

        def reserve(source=item, authorized=True, paths=("alpha",)):
            return queue.reserve_unavailable(
                [source], base=self.base, authorized=lambda row: authorized,
                paths=lambda rev, head: paths)

        plans = [self.first, plan(3, "alpha/sub"), plan(4, "other", resources=["schema"]), self.next]
        result = self.tick(plans=plans, reserved=reserve())
        self.assertEqual(["overlap", "overlap", "overlap", "passed"], [r["state"] for r in result["rows"]])
        self.assertEqual(self.next, result["selected"])
        self.assertEqual(["T-2"], self.calls)
        self.assertNotIn("hold", item)
        for overrides in (dict(source=dict(item, base="b" * 40)), dict(source=dict(item, tree="")),
                          dict(authorized=False), dict(authorized=1), dict(paths=["alpha", "extra"])):
            with self.assertRaises(ValueError):
                reserve(**overrides)
        def fail_store(*args):
            raise OSError("retained store unavailable")

        with self.assertRaises(OSError):
            queue.reserve_unavailable([item], base=self.base, authorized=lambda row: True, paths=fail_store)

    def test_protected_resources_and_dependencies(self):
        held = plan(3, "p", resources=["schema"], hold="review")
        blocked = plan(4, "q", resources=["schema"])
        depends = plan(5, "r")
        depends[0]["dependencies"] = ["T-3"]
        result = self.tick(plans=[held, blocked, depends, self.next])
        self.assertEqual(["held", "overlap", "held", "passed"], [r["state"] for r in result["rows"]])
        self.assertEqual(["T-2"], self.calls)

    def test_single_owner_and_bounded_backoff(self):
        def failed(base, plan):
            with self.assertRaises(BlockingIOError):
                self.tick()
            self.calls.append(plan)
            raise TimeoutError()

        states = [self.tick(plans=[self.first], now=t, prepare=failed)["rows"][0]["state"]
                  for t in (1000, 1059, 1060, 1359, 1360, 3000)]
        self.assertEqual(["backoff"] * 4 + ["exhausted"] * 2, states)
        self.assertEqual([self.first] * 3, self.calls)

    def test_subprocess_timeout_retries_only_the_affected_plan(self):
        ready = plan(3, "gamma")

        def check(base, items):
            result = self.prepare(base, items)
            if items == self.first:
                raise TimeoutExpired(["git", "diff"], timeout=8)
            if items == self.next:
                raise CalledProcessError(1, ["git", "diff", "--check"])
            return result

        for now, state, tries in ((1000, "backoff", 1), (1059, "backoff", 1),
                                  (1060, "backoff", 2), (1359, "backoff", 2),
                                  (1360, "exhausted", 3), (3000, "exhausted", 3)):
            result = self.tick(plans=[self.first, self.next, ready], now=now, prepare=check)
            self.assertEqual([(state, tries), ("failed", 1), ("passed", 1)],
                             [(r["state"], r["tries"]) for r in result["rows"]])
            self.assertEqual(ready, result["selected"])
        self.assertCountEqual(["T-1"] * 3 + ["T-2", "T-3"], self.calls)

    def test_refuse_receipt_for_another_revision(self):
        def changed(base, plan):
            return {**self.prepare(base, plan), "base": "c" * 40}

        self.assertEqual([], self.tick(prepare=changed)["selected"])
        self.assertEqual(self.first, self.tick(validator="v2")["selected"])

    def test_cleared_review_resumes_without_a_third_plan(self):
        def published(n):
            candidate = dict(head=str(n) * 40, base=self.base, tree="d" * 40)
            return dict(status="published", url=f"pr/{n}", intent={"candidate": candidate})

        first, second = published(1), published(2)
        path = self.root / "active-delivery.json"
        waiting = self.root / ("waiting-" + "1" * 40 + ".json")
        queue._save(waiting, first)
        queue._save(path, second)
        states = {"pr/1": "review", "pr/2": "review"}
        moves = []

        def observe(row, *, parked):
            return states[row["url"]]

        def move(row, *, park, action):
            moves.append((row["url"], park))
            return queue.move_published(self.root, row, park=park,
                                        authorize=lambda saved: states[saved["url"]] == action)

        def poll():
            records = [json.loads(p.read_bytes()) for p in sorted(self.root.glob("waiting-*.json"))]
            current = json.loads(path.read_bytes()) if path.exists() else {"status": "ready"}
            return queue.rotate_published(current, records, prepared=False, observe=observe, move=move)

        self.assertEqual(second, poll())
        self.assertFalse(moves)
        states["pr/1"] = "resume"
        self.assertEqual({"status": "ready"}, poll())
        self.assertFalse(path.exists())
        states["pr/1"] = "review"  # Review was requested again between polls.
        self.assertEqual({"status": "ready"}, poll())
        self.assertEqual([("pr/2", True)], moves)
        states["pr/1"] = "resume"
        self.assertEqual(first, poll())
        self.assertEqual(first, json.loads(path.read_bytes()))
        self.assertEqual([("pr/2", True), ("pr/1", False)], moves)

    def test_rotation_keeps_active_checks_and_requires_fresh_authority(self):
        active = {"status": "published"}
        waiting = [{"url": "unknown"}, {"url": "eligible"}]

        def observe(row, *, parked):
            if not parked:
                return current
            if row == waiting[0]:
                raise TimeoutError()
            return action

        for action in ("resume", "repair", "stale"):
            for current in ("ready", "unknown", "review"):
                attempts = []
                result = queue.rotate_published(
                    active, waiting, prepared=False, observe=observe,
                    move=lambda row, **kw: attempts.append(row) or False)
                self.assertEqual(active, result)
                self.assertEqual([active] if current == "review" else [], attempts)

    def test_revoked_lane_never_displaces_an_owner_or_blocks_an_authorized_resume(self):
        active = {"status": "published"}
        idle = {"status": "ready"}
        waiting = [{"url": "revoked"}, {"url": "authorized"}]
        moved = []

        def poll(record, parked):
            return queue.rotate_published(
                record, parked, prepared=False,
                observe=lambda row, parked: "resume" if parked else "review",
                can_resume=lambda row: row["url"] == "authorized",
                move=lambda row, **kw: moved.append(row) or True)

        self.assertEqual(active, poll(active, waiting[:1]))
        self.assertEqual(idle, poll(idle, waiting[:1]))
        self.assertEqual([], moved)
        self.assertEqual(waiting[1], poll(idle, waiting))
        self.assertEqual([waiting[1]], moved)

    def test_held_journal_survives_restart_does_not_claim_unrelated_work(self):
        candidate = dict(head="c" * 40, base=self.base, tree="d" * 40, changesets=["1" * 40])
        record = dict(status="published", url="pr/1", intent={"candidate": candidate})
        active = self.root / "active-delivery.json"
        queue._save(active, record)

        def move(park, allowed=True):
            return queue.move_published(self.root, record, park=park, authorize=lambda current: allowed)

        self.assertFalse(move(True, False))
        self.assertTrue(move(True))
        self.assertFalse(active.exists())
        self.assertEqual(self.next, self.tick(reserved=[self.first])["selected"])
        queue._save(active, {"status": "pending"})
        self.assertFalse(move(False))
        self.assertEqual({"status": "pending"}, json.loads(active.read_bytes()))
        active.unlink()
        self.assertTrue(move(False))
        self.assertEqual(record, json.loads(active.read_bytes()))
        with self.assertRaises(ValueError):
            queue.move_published(self.root, {**record, "status": "pending"},
                                 park=True, authorize=lambda _: True)
