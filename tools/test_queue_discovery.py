import unittest

from queue_discovery import classify, complete_connections, dispatch_scopes, fingerprint, overlap_groups
from queue_policy import schedule


def issue(**fields):
    return dict({"id": "uid", "identifier": "EX-1", "title": "Fix compact timestamp rendering",
                 "repository": "example", "team": "team", "project": "project", "created": "2025-01-01",
                 "description": "Paths:\n- src/render.py\n- tests/test_render.py\n"
                                "Acceptance criteria:\n- Render the date without truncation on narrow screens.",
                 "labels": [], "priority": 3, "revision": "r1", "unassigned": True, "permitted": True,
                 "dependencies_clear": True}, **fields)


def check(row, review=None):
    return classify(row, lambda p: p.startswith(("src/", "tests/")), review=review, exclude=["vendor sync"])


def approved(row):
    return {**{k: row[k] for k in ("id", "identifier", "revision")}, "approved": True,
            "fingerprint": fingerprint(row), "paths": ["src/render.py"],
            "criteria": {"date": "Format the full date in compact mode."}}


def page(key, after=None):
    return dict(nodes=[dict(id=key)], pageInfo=dict(hasNextPage=after is not None, endCursor=after))


class ConnectionTests(unittest.TestCase):
    def setUp(self):
        self.fields = ("dependencies", "labels")
        self.item = dict(id="one", updatedAt="v1", state={"name": "Todo"},
                         dependencies=page("a", "next"), labels=page("c", "next"))

    def test_only_missing_connections_are_read_and_each_cursor_is_local(self):
        calls = []
        def more(field, cursor):
            calls.append((field, cursor))
            node = dict(self.item)
            node[field] = page("b" if field == "dependencies" else "d")
            return node
        merged = complete_connections(self.item, self.fields, more)
        self.assertEqual(calls, [("dependencies", "next"), ("labels", "next")])
        self.assertEqual([n["id"] for n in merged["labels"]["nodes"]], ["c", "d"])
        self.assertEqual([n["id"] for n in merged["dependencies"]["nodes"]], ["a", "b"])
        self.assertEqual(self.item["dependencies"], page("a", "next"))
        self.assertEqual(complete_connections(merged, self.fields, self.fail), merged)

    def test_changed_or_malformed_page_never_authorizes_a_partial_issue(self):
        for change in (dict(id="other"), dict(updatedAt="v2"), dict(state={"name": "Done"}),
                       dict(dependencies=page("a")), dict(dependencies=page("b", "next")),
                       dict(dependencies=page("b", "")), dict(dependencies=page("")),
                       dict(dependencies=dict(nodes=[], pageInfo=dict(hasNextPage=False))),
                       dict(dependencies=dict(nodes=[dict(id="b")], pageInfo=dict(hasNextPage=0)))):
            with self.subTest(change=change), self.assertRaises(ValueError):
                complete_connections(self.item, self.fields, lambda *_: dict(self.item, **change))

    def test_exhausted_budget_does_not_spend_another_read_or_return_incomplete_data(self):
        calls = []
        def more(field, cursor):
            calls.append((field, cursor))
            return dict(self.item, dependencies=page("b"))
        with self.assertRaises(ValueError):
            complete_connections(self.item, self.fields, more, max_reads=1)
        self.assertEqual(calls, [("dependencies", "next")])


class DiscoveryTests(unittest.TestCase):
    def test_only_shortfall_with_urgent_and_fast(self):
        items = []
        for key, tags in [("slow", []), ("expedite", ["Fast"]), ("now", ["Urgent"])]:
            result = check(issue(labels=tags))
            self.assertIsNone(result["hold"])
            items.append(dict(result, id=key, state="backlog", group=key, actionable=True,
                              dependencies_clear=True))
        self.assertEqual(schedule(items, 4, ["x", "y"])["promote"], ["now", "expedite"])

    def test_hard_gates_win_over_reviews(self):
        for change in ({"dependencies_clear": False}, {"permitted": False}, {"unassigned": False},
                       {"title": "Discuss compact screens"}, {"labels": ["Planning"]},
                       {"labels": ["Blocked"]}, {"labels": ["Vendor sync"]},
                       {"description": "Wait for approval before changing the implementation."}):
            row = issue(**change)
            with self.subTest(change=change):
                verdict = check(row, approved(row))
                self.assertTrue(verdict["hold"])
                self.assertFalse(verdict["review_pending"])

    def test_labels_do_not_turn_planning_into_implementation(self):
        for title in ("Propose changes for compact screen", "Determine whether the fix is a good idea",
                      "Do not start compact timestamp changes", "Don't implement the fix",
                      "Add support for considering options", "Fix rendering? Ask the team",
                      "Evaluate the timestamp format", "Add compact formatting. No code yet."):
            for label in ("Feature", "Bug", "Implementation"):
                row = issue(title=title, labels=[label, "Fast", "Urgent"])
                with self.subTest(title=title, label=label):
                    for verdict in (check(row), check(row, approved(row))):
                        self.assertTrue(verdict["hold"])
                        self.assertFalse(verdict["review_pending"])
        bug = issue(title="Compact timestamp truncated", labels=["Bug"])
        self.assertTrue(check(bug)["hold"])
        self.assertTrue(check(bug)["review_pending"])
        self.assertIsNone(check(bug, approved(bug))["hold"])

    def test_deferred_checklists_cannot_be_overridden(self):
        for suffix in ("don't start", "don’t start", "do not change yet", "not approved", "awaiting feedback"):
            for field in ("title", "description"):
                row = issue()
                row[field] += f" ({suffix})"
                with self.subTest(suffix=suffix, field=field):
                    for verdict in (check(row), check(row, approved(row))):
                        self.assertTrue(verdict["hold"])
                        self.assertFalse(verdict["review_pending"])

    def test_ordinary_prose_needs_an_independent_and_current_decision(self):
        row = issue(description="When a date overflows, switch to the short form.")
        self.assertTrue(check(row)["review_pending"])
        review = approved(row)
        self.assertIsNone(check(row, review)["hold"])
        for field in ("id", "identifier", "project", "team", "repository", "title",
                      "description", "revision", "created"):
            self.assertTrue(check(dict(row, **{field: row[field] + "x"}), review)["hold"])
        for edit in ({"labels": ["Fast"]}, {"priority": 1}):
            self.assertTrue(check(dict(row, **edit), review)["hold"])

    def test_exact_paths_and_concrete_criteria(self):
        row = issue()
        result = check(row)
        self.assertEqual(result["paths"], ["src/render.py", "tests/test_render.py"])
        self.assertIn("acceptance-1", result["criteria"])
        for paths in ([], ["src/*"], ["src/../ops/run"], ["/src/ok.py"], ["ops/prepare"],
                      ["src/one", "src/ONE"], ["src/hello\n"], ["src/.env"], ["src/one", "src/one"]):
            self.assertTrue(check(row, dict(approved(row), paths=paths))["hold"])
        for criteria in ({}, {"one": ""}, {"one": "done"}, [], None):
            self.assertTrue(check(row, dict(approved(row), criteria=criteria))["hold"])
        self.assertTrue(check(issue(description="Files: src/date.py\nTests: only sanity tests"))["hold"])

    def test_overlap_is_transitive_and_does_not_merge_approved_groups(self):
        rows = {"a": dict(paths=["src/a"], groups=["layout"]),
                "c": dict(paths=["src/other"], resources=["date"]),
                "b": dict(paths=["src/A"], resources=["Date"]),
                "d": dict(paths=["src/unique"])}
        self.assertEqual(overlap_groups(rows), {"a": "layout", "b": "layout", "c": "layout", "d": "scope/d"})
        rows["c"]["groups"] = ["clock"]
        self.assertEqual(overlap_groups(rows), {"a": None, "b": None, "c": None, "d": "scope/d"})

    def test_dispatch_keeps_unselected_bridges_out_of_priority_and_capacity(self):
        entries = {k: dict(paths=["src/" + k + ".py"], resources=["unit/" + k]) for k in "abcd"}
        entries["bridge"] = dict(paths=["src/a.py", "src/b.py"], resources=["unit/c", "unit/d"])
        for hold in (None, "waiting for dependency"):
            entries["bridge"]["hold"] = hold
            bindings, carry = dispatch_scopes(entries)
            self.assertFalse(carry)
            self.assertEqual(len({x["group"] for x in bindings.values()}), 5)
            for state in ("todo", "backlog"):
                rows = [dict(item, id=k, state=state, priority=1 if k in "abcd" else 2,
                             actionable=True, dependencies_clear=True) for k, item in bindings.items()]
                plan = schedule(rows, 4, [])
                self.assertEqual(plan["start" if state == "todo" else "promote"], list("abcd"))
                self.assertEqual(plan["waiting"]["bridge"], hold or "overlap")
            busy, _ = dispatch_scopes(entries, owners=["bridge"])
            self.assertTrue(all(busy[k]["hold"] for k in "abcd"))

    def test_direct_binding_survives_missing_owner_until_explicit_release(self):
        original = {"owner": dict(paths=["src/Clock.py"], groups=["layout"], resources=["clock"])}
        rows = {"source": dict(paths=["src/clock.py"]),
                "test": dict(paths=["tests/check.py"], resources=["CLOCK"]),
                "other": dict(paths=["src/other.py"], groups=["layout"]),
                "new": dict(paths=["src/new.py"]), "free": dict(paths=["src/free.py"])}
        changed = dict(rows, owner=dict(paths=["src/new.py"]))
        bindings, carry = dispatch_scopes(changed, owners=["owner"], previous=original)
        self.assertEqual(bindings["owner"]["hold"], "reserved work group changed")
        self.assertIsNone(bindings["free"]["hold"])
        missing, again = dispatch_scopes(rows, owners=["owner"], protected=carry)
        self.assertEqual(again, carry)
        for key in ("source", "test", "other", "new"):
            self.assertTrue(bindings[key]["hold"])
            self.assertTrue(missing[key]["hold"])
        fresh, carry = dispatch_scopes(rows, protected=again)
        self.assertFalse(carry)
        self.assertFalse(any(entry["hold"] for entry in fresh.values()))

    def test_ambiguous_assignment_blocks_itself_and_retains_every_owned_group(self):
        rows = {"bridge": dict(paths=["src/render.py"], groups=["clock", "layout"]),
                "time": dict(groups=["clock"]), "view": dict(groups=["layout"]),
                "review": dict(groups=["clock"], hold="approval")}
        bindings, _ = dispatch_scopes(rows)
        self.assertIsNone(bindings["bridge"]["group"])
        self.assertEqual(bindings["bridge"]["hold"], "ambiguous work groups")
        self.assertFalse(bindings["time"]["hold"] or bindings["view"]["hold"])
        bindings, _ = dispatch_scopes(rows, owners=["bridge"])
        self.assertTrue(bindings["time"]["hold"] and bindings["view"]["hold"])
        self.assertEqual(bindings["review"]["hold"], "approval")
