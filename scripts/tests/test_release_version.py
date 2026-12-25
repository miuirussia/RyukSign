from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[2]


class ReleaseVersionTests(unittest.TestCase):
    def test_make_passes_version_settings_to_xcodebuild(self):
        result = subprocess.run(
            ["make", "-n", "MARKETING_VERSION=4.3.2", "RYUKSIGN_REVISION=1", "CURRENT_PROJECT_VERSION=123"],
            cwd=ROOT, capture_output=True, text=True, check=True)
        command = result.stdout.split("xcodebuild", 1)[1].split("\n\n", 1)[0]
        self.assertIn('MARKETING_VERSION="4.3.2"', command)
        self.assertIn('CURRENT_PROJECT_VERSION="123"', command)
        self.assertIn('RYUKSIGN_REVISION="1"', command)

    def verify_ipa(self, app_version="4.3.2", app_build="123", extension_version="4.3.2",
                   app_revision=1, extension_revision=1, extension_build="123",
                   expected_version="4.3.2-r1"):
        with tempfile.TemporaryDirectory() as temporary:
            ipa_path = Path(temporary) / "RyukSign.ipa"
            with zipfile.ZipFile(ipa_path, "w") as ipa:
                for name, version, build, revision in (
                    ("Payload/RyukSign.app/Info.plist", app_version, app_build, app_revision),
                    ("Payload/RyukSign.app/PlugIns/Widget.appex/Info.plist", extension_version, extension_build, extension_revision),
                ):
                    info = {"CFBundleShortVersionString": version, "CFBundleVersion": build}
                    if revision is not None:
                        info["IPESelfUpdateRevision"] = revision
                    ipa.writestr(name, plistlib.dumps(info))
            return subprocess.run(
                [sys.executable, str(ROOT / "scripts/verify-ipa-version.py"),
                 str(ipa_path), expected_version, "123"],
                capture_output=True, text=True)

    def test_matching_ipa_passes(self):
        result = self.verify_ipa()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_new_base_resets_revision(self):
        result = self.verify_ipa(app_version="4.3.3", extension_version="4.3.3",
                                 app_revision=0, extension_revision=0,
                                 expected_version="4.3.3")
        self.assertEqual(result.returncode, 0, result.stderr)
        result = self.metadata("4.3.3")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("revision=0\n", result.stdout)

    def test_bundles_advertise_shared_contract(self):
        for path in ("RyukSign/Resources/Info.plist", "RyukSignWidgetExtension/Info.plist", "RyukSignTunnel/Info.plist"):
            info = plistlib.loads((ROOT / path).read_bytes())
            self.assertEqual(info["IPESelfUpdateRevision"], "$(RYUKSIGN_REVISION)")
            self.assertNotIn("RyukSignRevision", info)
            self.assertNotIn("RyukSignSelfUpdate", info)
        info = plistlib.loads((ROOT / "RyukSign/Resources/Info.plist").read_bytes())
        self.assertIs(info["IPESelfUpdate"], True)

    def test_wrong_app_version_blocks_release(self):
        result = self.verify_ipa(app_version="4.3.1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("CFBundleShortVersionString", result.stderr)

    def test_wrong_build_blocks_release(self):
        result = self.verify_ipa(app_build="122")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("CFBundleVersion", result.stderr)

    def test_wrong_extension_version_blocks_release(self):
        result = self.verify_ipa(extension_version="1.0")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Widget.appex/Info.plist", result.stderr)

    def test_revision_metadata_accepts_integer_and_decimal_string(self):
        result = self.verify_ipa(app_revision="1", extension_revision="1")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_missing_or_wrong_revision_blocks_release_on_app_and_extension(self):
        for field in ("app_revision", "extension_revision"):
            for value in (None, 0, 2, "r1", "-1", True, 1.5, "01", 2**63):
                with self.subTest(field=field, value=value):
                    result = self.verify_ipa(**{field: value})
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("IPESelfUpdateRevision", result.stderr)

    def test_wrong_extension_build_blocks_release(self):
        result = self.verify_ipa(extension_build="122")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("CFBundleVersion", result.stderr)

    def test_full_release_version_cannot_be_an_apple_short_version(self):
        result = self.verify_ipa(app_version="4.3.2-r1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("CFBundleShortVersionString", result.stderr)

    def test_legacy_base_release_allows_missing_or_zero_revision(self):
        for revision in (None, 0, "0"):
            with self.subTest(revision=revision):
                result = self.verify_ipa(app_revision=revision, extension_revision=revision,
                                         expected_version="4.3.2")
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_legacy_base_release_rejects_nonzero_revision(self):
        result = self.verify_ipa(expected_version="4.3.2")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("IPESelfUpdateRevision", result.stderr)

    def metadata(self, version=None, revision="1"):
        import json
        command = [sys.executable, str(ROOT / "scripts/release_version.py")]
        if version is not None:
            command.append(version)
        settings = [{"target": "RyukSign", "buildSettings": {
            "MARKETING_VERSION": "4.3.2", "RYUKSIGN_REVISION": revision}}]
        return subprocess.run(command, input=json.dumps(settings), capture_output=True, text=True)

    def test_release_metadata_for_explicit_base_and_revisions(self):
        for version, revision in (("4.3.2", 0), ("4.3.2-r1", 1), ("4.3.2-r2", 2), ("4.3.2-r10", 10)):
            with self.subTest(version=version):
                result = self.metadata(version)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(dict(line.split("=", 1) for line in result.stdout.splitlines()), {
                    "version": version, "base": "4.3.2", "revision": str(revision), "tag": f"v{version}"})

    def test_project_default_composes_base_and_revision(self):
        for revision in ("1", "2", "10", 1):
            result = self.metadata(revision=revision)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn(f"version=4.3.2-r{revision}\n", result.stdout)

    def test_project_legacy_override_emits_zero_revision(self):
        result = self.metadata(revision="0")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("version=4.3.2\n", result.stdout)
        self.assertIn("revision=0\n", result.stdout)
        result = subprocess.run(["make", "-n", "RYUKSIGN_REVISION=0"], cwd=ROOT,
                                capture_output=True, text=True, check=True)
        self.assertIn('RYUKSIGN_REVISION="0"', result.stdout)

    def test_invalid_release_versions_are_rejected(self):
        for version in ("4.3", "4.3.2-r0", "4.3.2-r01", "4.3.2-beta", "4.3.2-r-1", "4.3.2-r1\n"):
            with self.subTest(version=version):
                result = self.metadata(version)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")


if __name__ == "__main__":
    unittest.main()
