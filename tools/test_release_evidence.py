import hashlib
import io
import stat
import unittest
import warnings
import zipfile

from queue_policy import eligible_done
from release_evidence import artifact_json, bind_release


def archive(data, *, duplicate=False, link=False):
    output = io.BytesIO()
    entry = zipfile.ZipInfo("receipt.json")
    if link:
        entry.external_attr = stat.S_IFLNK << 16
    with warnings.catch_warnings(), zipfile.ZipFile(output, "w", zipfile.ZIP_DEFLATED) as bundle:
        warnings.simplefilter("ignore", UserWarning)
        bundle.writestr(entry, data)
        if duplicate:
            bundle.writestr(entry, data)
    raw = output.getvalue()
    return raw, "sha256:" + hashlib.sha256(raw).hexdigest()


class ReleaseEvidenceTest(unittest.TestCase):
    def test_reads_only_one_document_from_authenticated_bytes(self):
        raw, digest = archive(b'{"value":1}')
        self.assertEqual(artifact_json(raw, digest, "receipt.json"), {"value": 1})
        for data, sha in [(raw + b".", digest), archive(b'{"value":1,"value":2}'),
                          archive(b'[]'), archive(b" " * 262144 + b"{}"),
                          archive(b"{}", link=True), archive(b"{}", duplicate=True)]:
            with self.assertRaises(ValueError):
                artifact_json(data, sha, "receipt.json")
        with self.assertRaises(ValueError):
            artifact_json(raw, digest, "other.json")

    def setUp(self):
        self.context = {"id": "one", "interval": "open", "scope": "abc",
                        "repository": "org/source", "target": "staging", "member": "a" * 40}
        self.proof = dict(self.context, merge="b" * 40, contained=True, member_verified=True)
        self.review = dict(self.context, requires="production", criteria={"readback": "passed"},
                           release_scope=["api", "web"])
        self.source = "c" * 40
        self.record = {"repository": "org/source", "source": self.source, "component": "api",
                       "run": 5, "attempt": 2, "artifact": 9, "digest": "sha256:" + "d" * 64,
                       "outcome": "applied"}
        self.records = {"api": self.record, "web": dict(self.record, component="web", artifact=12)}

    def receipt(self, validate=None, covered=True):
        return bind_release(self.review, self.proof, self.source, covers=lambda *_: covered,
                            resolve=lambda _, name: self.records.get(name), validate=validate)

    def test_receipt_satisfies_exact_issue_after_all_components_apply(self):
        result = self.receipt()
        self.assertTrue(eligible_done(self.context, self.review, dict(self.proof, release=result)))
        self.assertEqual(result["applied_scope"], ["api", "web"])
        self.assertIsNone(self.receipt(covered=False))
        self.records.pop("web")
        self.assertIsNone(self.receipt())

    def test_attached_receipt_is_bound_to_the_entire_review_and_current_proof(self):
        for requirement in ("production", "live"):
            self.review["requires"] = requirement
            receipt = self.receipt(validate=lambda message: True)
            proof = dict(self.proof, release=receipt)
            self.assertTrue(eligible_done(self.context, self.review, proof))
            for key, value in dict(id="another", interval="reopened", scope="next", repository="fork",
                                   target="next", member="f"*40).items():
                with self.subTest(requirement=requirement, field=key):
                    changed = {key: value}
                    self.assertFalse(eligible_done(dict(self.context, **changed), dict(self.review, **changed),
                                                   dict(proof, **changed)))
                    self.assertFalse(eligible_done(dict(self.context, **changed), self.review, proof))
                    self.assertFalse(eligible_done(self.context, self.review, dict(proof, **changed)))
                    self.assertFalse(eligible_done(self.context, self.review,
                                                   dict(proof, release=dict(receipt, **changed))))
            for change in (dict(criteria={"readback": "changed"}), dict(release_paths=["next"]),
                           dict(release_channel="other"), dict(release_scope=["api"]),
                           dict(requires="production" if requirement == "live" else "live")):
                self.assertFalse(eligible_done(self.context, dict(self.review, **change), proof))
            self.assertFalse(eligible_done(self.context, self.review, dict(proof, merge="e"*40)))
            receipt["records"][0]["attempt"] += 1
            self.assertFalse(eligible_done(self.context, self.review, proof))

    def test_unverified_or_mismatched_component_defers_the_whole_issue(self):
        for field, bad in [("source", "0" * 40), ("component", "web"), ("repository", "fork"),
                           ("run", True), ("attempt", 0), ("artifact", "9"), ("digest", ""),
                           ("outcome", "unchanged"), ("outcome", "rollback")]:
            self.records["api"] = dict(self.record, **{field: bad})
            self.assertIsNone(self.receipt(), field)
        self.records["api"] = {"verified": True}
        self.assertIsNone(self.receipt())

    def test_malformed_review_and_reopened_issue_are_held(self):
        for bad in ("api", [], ["api", "api"], ["web", "api"], [None]):
            self.review["release_scope"] = bad
            self.assertIsNone(self.receipt())
        self.review["release_scope"] = ["api"]
        for field in self.context:
            self.proof = dict(self.proof, **self.context)
            self.proof[field] = "other"
            self.assertIsNone(self.receipt())

    def test_live_validation_cannot_be_replayed_after_evidence_changes(self):
        self.review["requires"] = "live"
        self.review["live_validated"] = True
        self.assertIsNone(self.receipt())
        messages = []
        self.assertIsNone(self.receipt(messages.append))
        verify = lambda data: data == messages[0]
        result = self.receipt(verify)
        self.assertTrue(eligible_done(self.context, self.review, dict(self.proof, release=result)))
        self.record["attempt"] += 1
        self.assertIsNone(self.receipt(verify))
        self.record["attempt"] -= 1
        self.review["release_paths"] = ["changed"]
        self.assertIsNone(self.receipt(verify))
        del self.review["release_paths"]
        self.review["criteria"]["readback"] = "revised"
        self.assertIsNone(self.receipt(verify))
