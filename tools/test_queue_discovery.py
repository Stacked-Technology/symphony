import unittest

from queue_discovery import classify, fingerprint, overlap_groups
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
