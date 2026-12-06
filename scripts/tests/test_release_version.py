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
            ["make", "-n", "MARKETING_VERSION=4.3.2", "CURRENT_PROJECT_VERSION=123"],
            cwd=ROOT, capture_output=True, text=True, check=True)
        command = result.stdout.split("xcodebuild", 1)[1].split("\n\n", 1)[0]
        self.assertIn('MARKETING_VERSION="4.3.2"', command)
        self.assertIn('CURRENT_PROJECT_VERSION="123"', command)

    def verify_ipa(self, app_version="4.3.2", app_build="123", extension_version="4.3.2"):
        with tempfile.TemporaryDirectory() as temporary:
            ipa_path = Path(temporary) / "RyukSign.ipa"
            with zipfile.ZipFile(ipa_path, "w") as ipa:
                for name, version, build in (
                    ("Payload/RyukSign.app/Info.plist", app_version, app_build),
                    ("Payload/RyukSign.app/PlugIns/Widget.appex/Info.plist", extension_version, "123"),
                ):
                    ipa.writestr(name, plistlib.dumps({
                        "CFBundleShortVersionString": version, "CFBundleVersion": build}))
            return subprocess.run(
                [sys.executable, str(ROOT / "scripts/verify-ipa-version.py"),
                 str(ipa_path), "4.3.2", "123"],
                capture_output=True, text=True)

    def test_matching_ipa_passes(self):
        result = self.verify_ipa()
        self.assertEqual(result.returncode, 0, result.stderr)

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


if __name__ == "__main__":
    unittest.main()
