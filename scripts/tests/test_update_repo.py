import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class UpdateRepositoryTests(unittest.TestCase):
    def run_update(self, release, tag="v4.3.2", catalog=None, pending_release=None):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        folder = Path(temporary.name)
        (folder / "app-repo.json").write_text(
            json.dumps(catalog) if catalog is not None else (ROOT / "app-repo.json").read_text())
        (folder / "release.json").write_text(json.dumps(release))
        if pending_release is not None:
            (folder / "pending-release.json").write_text(json.dumps(pending_release))
        curl = folder / "curl"
        curl.write_text('#!/bin/sh\nfor arg do last="$arg"; done\nprintf "%s" "$last" > request-url\n'
                        'if [ -f pending-release.json ]; then\n'
                        'cat pending-release.json\nrm pending-release.json\nelse\ncat release.json\nfi\n')
        curl.chmod(0o755)
        env = dict(os.environ, PATH=f"{folder}:{os.environ['PATH']}",
                   RELEASE_REPO="test-owner/fork", RELEASE_TAG=tag, REPO_BRANCH="main", RETRY_DELAY="0")
        env.pop("GH_TOKEN", None)
        result = subprocess.run(["sh", str(ROOT / "scripts/update-repo.sh")],
                                cwd=folder, env=env, capture_output=True, text=True)
        return result, folder

    @staticmethod
    def release(version="4.3.2"):
        return {"tag_name": f"v{version}", "draft": False, "prerelease": False,
                "published_at": "2026-12-06T12:00:00Z", "assets": [
                    {"name": "notes.txt", "size": 1, "browser_download_url": "https://example.com/notes"},
                    {"name": "RyukSign.ipa", "size": 123456, "state": "uploaded",
                     "browser_download_url": f"https://github.com/test-owner/fork/releases/download/v{version}/RyukSign.ipa"}]}

    @staticmethod
    def legacy_catalog():
        catalog = json.loads((ROOT / "app-repo.json").read_text())
        app = catalog["apps"][0]
        app.update(version="4.3.0", versionDate="2026-12-02T03:07:32Z", size=100,
                   downloadURL="https://example.com/4.3.0.ipa", versions=[])
        return catalog

    def test_selected_release_and_fork_urls(self):
        result, folder = self.run_update(self.release(), catalog=self.legacy_catalog())
        self.assertEqual(result.returncode, 0, result.stderr)
        catalog = json.loads((folder / "app-repo.json").read_text())
        app = catalog["apps"][0]
        self.assertEqual(catalog["website"], "https://github.com/test-owner/fork")
        self.assertIn("test-owner/fork", catalog["sourceURL"])
        self.assertEqual(app["version"], "4.3.2")
        self.assertEqual(app["size"], 123456)
        self.assertEqual(app["versions"][0]["downloadURL"], self.release()["assets"][1]["browser_download_url"])
        self.assertTrue((folder / "request-url").read_text().endswith("/repos/test-owner/fork/releases/tags/v4.3.2"))

    def test_history_is_preserved_and_current_version_not_duplicated(self):
        result, folder = self.run_update(self.release(), catalog=self.legacy_catalog())
        self.assertEqual(result.returncode, 0, result.stderr)
        catalog = json.loads((folder / "app-repo.json").read_text())
        catalog["apps"][0]["versions"].append({
            "version": "4.3.1", "date": "2026-12-01T00:00:00Z", "size": 100,
            "downloadURL": "https://github.com/test-owner/fork/releases/download/v4.3.1/RyukSign.ipa"})
        (folder / "app-repo.json").write_text(json.dumps(catalog))
        env = dict(os.environ, PATH=f"{folder}:{os.environ['PATH']}",
                   RELEASE_REPO="test-owner/fork", RELEASE_TAG="v4.3.2")
        env.pop("GH_TOKEN", None)
        repeat = subprocess.run(["sh", str(ROOT / "scripts/update-repo.sh")],
                                cwd=folder, env=env, capture_output=True, text=True)
        self.assertEqual(repeat.returncode, 0, repeat.stderr)
        versions = json.loads((folder / "app-repo.json").read_text())["apps"][0]["versions"]
        self.assertEqual([entry["version"] for entry in versions], ["4.3.2", "4.3.1", "4.3.0"])

    def test_historical_release_keeps_current_metadata_and_sorts_stable_history(self):
        catalog = json.loads((ROOT / "app-repo.json").read_text())
        current = {"version": "4.10.0", "versionDate": "2026-12-05T00:00:00Z",
                   "size": 200, "downloadURL": "https://example.com/4.10.0.ipa"}
        app = catalog["apps"][0]
        app.update(current)
        app["versions"] = [
            {"version": "4.9.0", "downloadURL": "https://example.com/4.9.0.ipa"},
            {"version": "4.10.0", "date": current["versionDate"],
             "size": current["size"], "downloadURL": current["downloadURL"]},
            {"version": "4.3.2", "downloadURL": "https://example.com/stale.ipa"},
            {"version": "4.11.0-beta", "downloadURL": "https://example.com/beta.ipa"},
        ]
        result, folder = self.run_update(self.release(), catalog=catalog)
        self.assertEqual(result.returncode, 0, result.stderr)
        updated = json.loads((folder / "app-repo.json").read_text())["apps"][0]
        self.assertEqual({key: updated[key] for key in current}, current)
        self.assertEqual([entry["version"] for entry in updated["versions"]],
                         ["4.10.0", "4.9.0", "4.3.2"])
        self.assertEqual(updated["versions"][-1]["downloadURL"],
                         self.release()["assets"][1]["browser_download_url"])

    def test_historical_release_preserves_current_version_missing_from_history(self):
        catalog = json.loads((ROOT / "app-repo.json").read_text())
        catalog["apps"][0].update(version="4.10.0", versions=[])
        before = catalog["apps"][0].copy()
        result, folder = self.run_update(self.release(), catalog=catalog)
        self.assertEqual(result.returncode, 0, result.stderr)
        updated = json.loads((folder / "app-repo.json").read_text())["apps"][0]
        for key in ("version", "versionDate", "size", "downloadURL"):
            self.assertEqual(updated[key], before[key])
        self.assertEqual([entry["version"] for entry in updated["versions"]],
                         ["4.10.0", "4.3.2"])

    def test_missing_ipa_does_not_change_catalog(self):
        release = self.release()
        release["assets"] = []
        result, folder = self.run_update(release)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((folder / "app-repo.json").read_text(), (ROOT / "app-repo.json").read_text())

    def test_waits_until_ipa_finishes_uploading(self):
        for state in ("missing", "new"):
            with self.subTest(state=state):
                pending = self.release()
                if state == "missing":
                    pending["assets"] = []
                else:
                    pending["assets"][1]["state"] = state
                result, folder = self.run_update(self.release(), catalog=self.legacy_catalog(),
                                                 pending_release=pending)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("Waiting for the release IPA", result.stdout)
                catalog = json.loads((folder / "app-repo.json").read_text())
                self.assertEqual(catalog["apps"][0]["size"], 123456)

    def test_unfinished_upload_does_not_change_catalog(self):
        release = self.release()
        release["assets"][1]["state"] = "new"
        result, folder = self.run_update(release)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((folder / "app-repo.json").read_text(), (ROOT / "app-repo.json").read_text())

    def test_revision_history_orders_numerically_after_legacy_base(self):
        catalog = json.loads((ROOT / "app-repo.json").read_text())
        catalog["apps"][0].update(version="4.3.2", versions=[])
        for revision in (1, 2, 10):
            version = f"4.3.2-r{revision}"
            result, folder = self.run_update(self.release(version), tag=f"v{version}", catalog=catalog)
            self.assertEqual(result.returncode, 0, result.stderr)
            catalog = json.loads((folder / "app-repo.json").read_text())
            self.assertEqual(catalog["apps"][0]["version"], version)
        self.assertEqual([entry["version"] for entry in catalog["apps"][0]["versions"]],
                         ["4.3.2-r10", "4.3.2-r2", "4.3.2-r1", "4.3.2"])

    def test_historical_revision_and_base_do_not_demote_current_metadata(self):
        catalog = json.loads((ROOT / "app-repo.json").read_text())
        current = {"version": "4.3.2-r10", "versionDate": "2026-12-05T00:00:00Z",
                   "size": 200, "downloadURL": "https://example.com/current.ipa"}
        catalog["apps"][0].update(current, versions=[])
        for version in ("4.3.2-r1", "4.3.2-r2", "4.3.2"):
            with self.subTest(version=version):
                result, folder = self.run_update(self.release(version), tag=f"v{version}", catalog=catalog)
                self.assertEqual(result.returncode, 0, result.stderr)
                app = json.loads((folder / "app-repo.json").read_text())["apps"][0]
                self.assertEqual({key: app[key] for key in current}, current)
                self.assertEqual([entry["version"] for entry in app["versions"]], ["4.3.2-r10", version])

    def test_invalid_revision_release_does_not_change_catalog(self):
        for version in ("4.3.2-r0", "4.3.2-r01", "4.3.2-r-1", "4.3.2-r1-beta"):
            with self.subTest(version=version):
                result, folder = self.run_update(self.release(version), tag=f"v{version}")
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual((folder / "app-repo.json").read_text(), (ROOT / "app-repo.json").read_text())

    def test_latest_release_fallback(self):
        result, folder = self.run_update(self.release(), tag="")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((folder / "request-url").read_text().endswith("/releases/latest"))

    def test_prerelease_does_not_change_catalog(self):
        release = self.release()
        release["prerelease"] = True
        result, folder = self.run_update(release)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((folder / "app-repo.json").read_text(), (ROOT / "app-repo.json").read_text())


if __name__ == "__main__":
    unittest.main()
