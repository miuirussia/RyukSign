import plistlib
import sys
import zipfile

from release_version import parse_revision, parse_version


def verify(ipa_path, version, build):
    base, revision = parse_version(version)
    app = "Payload/RyukSign.app/"
    with zipfile.ZipFile(ipa_path) as ipa:
        plists = [app + "Info.plist"] + sorted(
            name for name in ipa.namelist()
            if name.startswith(app) and name.endswith(".appex/Info.plist")
        )
        for name in plists:
            info = plistlib.loads(ipa.read(name))
            for key, expected in (("CFBundleShortVersionString", base),
                                  ("CFBundleVersion", build)):
                actual = info.get(key)
                if actual != expected:
                    raise SystemExit(f"{name}: {key} is {actual!r}; expected {expected!r}")
            raw_revision = info.get("IPESelfUpdateRevision", 0 if revision == 0 else None)
            try:
                actual_revision = parse_revision(raw_revision)
            except ValueError:
                actual_revision = None
            if actual_revision != revision:
                raise SystemExit(f"{name}: IPESelfUpdateRevision is {raw_revision!r}; expected {revision}")
            print(f"Verified {name}: version {version}, build {build}")


if __name__ == "__main__":
    verify(*sys.argv[1:])
