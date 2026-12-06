import plistlib
import sys
import zipfile


def verify(ipa_path, version, build):
    app = "Payload/RyukSign.app/"
    with zipfile.ZipFile(ipa_path) as ipa:
        plists = [app + "Info.plist"] + sorted(
            name for name in ipa.namelist()
            if name.startswith(app) and name.endswith(".appex/Info.plist")
        )
        for name in plists:
            info = plistlib.loads(ipa.read(name))
            for key, expected in (("CFBundleShortVersionString", version),
                                  ("CFBundleVersion", build)):
                actual = info.get(key)
                if actual != expected:
                    raise SystemExit(f"{name}: {key} is {actual!r}; expected {expected!r}")
            print(f"Verified {name}: version {version}, build {build}")


if __name__ == "__main__":
    verify(*sys.argv[1:])
