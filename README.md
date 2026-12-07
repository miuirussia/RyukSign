# RyukSign

[![GitHub Release](https://img.shields.io/github/v/release/miuirussia/RyukSign?include_prereleases)](https://github.com/miuirussia/RyukSign/releases)
[![GitHub Downloads (all assets, all releases)](https://img.shields.io/github/downloads/miuirussia/RyukSign/total)](https://github.com/miuirussia/RyukSign/releases)
[![GitHub License](https://img.shields.io/github/license/miuirussia/RyukSign?color=%23C96FAD)](https://github.com/miuirussia/RyukSign/blob/main/LICENSE)

RyukSign signs and installs iOS apps on device using your own certificate. This fork is based on [RyukSign](https://github.com/faroukbmiled/RyukSign) by [faroukbmiled](https://github.com/faroukbmiled), which is a fork of [Feather](https://github.com/claration/Feather) by [claration](https://github.com/claration), with a Tweak Manager, a file transfer server, a better download manager and curated repositories added on top. Upstream attribution is kept, see [Acknowledgements](#acknowledgements).

<p align="center"><picture><source media="(prefers-color-scheme: dark)" srcset=".github/images/Image-dark.png"><source media="(prefers-color-scheme: light)" srcset=".github/images/Image-light.png"><img alt="RyukSign" src=".github/images/Image-light.png"></picture></p>

## Features

From Feather:

- Sign and install apps with a `.p12` and `.mobileprovision` pair (Zsign)
- [AltStore](https://faq.altstore.io/distribute-your-apps/make-a-source#apps) repository support
- Detailed app and certificate info
- Signing options for appearance, Files app support, compatibility patching and Liquid Glass
- No tracking or analytics

Added in RyukSign:

- **Tweak Manager:** import, organize and inject `.dylib`, `.deb`, `.framework`, `.bundle` and `.appex` files, with per file settings and a dependency inspector
- **Downloads:** background downloads with Live Activities, Dynamic Island and an in-app overlay
- **File Transfer:** upload IPAs and tweaks from a browser or mount over WebDAV, with optional password
- **Updates:** see which Library apps have a newer version in your sources, pick or pin the source, or ignore an app
- **Self-updates:** use an iOS Patch Engine server to download and sign RyukSign updates with your selected certificate, then install over OTA
- **Sources:** offline copies that open instantly, favorites, sorting and combined news
- Curated repositories and a configurable tab bar

## How it works

Apps are signed on device with Zsign using your certificate pair, then installed one of two ways.

**Local server.** RyukSign hosts the IPA on a local HTTPS server (certificates from [backloop.dev](https://backloop.dev/)) and opens `itms-services://?action=download-manifest&url=<PLIST_URL>`. On iOS 18 this needs the `Associated Domains`, `Custom Network Protocol`, `MDM Managed Associated Domains` and `Network Extensions` entitlements. Without them, the manifest can be served by an external server such as [plistserver](https://github.com/nekohaxx/plistserver) while the IPA stays local.

**Pairing.** With a [pairing file](https://github.com/jkcoxson/idevice_pair) and a VPN, RyukSign connects to `10.7.0.1` over AFC, uploads the IPA to `/PublicStaging/` and installs it directly, like `ideviceinstaller` but on device. A computer is needed once to create the pairing file.

## Download

Get the latest `.ipa` from [Releases](https://github.com/miuirussia/RyukSign/releases).

## Building

Requires Xcode 26.6+. See [CONTRIBUTING.md](.github/CONTRIBUTING.md) for details.

```bash
git clone --recursive https://github.com/miuirussia/RyukSign.git
cd RyukSign
make deps
open RyukSign.xcworkspace
```

`make deps` fetches the SSL pack for the local install server. Set your own team in Xcode to sign. Use `make maccatalyst` to build the Mac Catalyst app.

## GitHub Actions

Pushes to `main` and pull requests build an unsigned IPA artifact. To publish a release,
run **Build and Release** manually with a version such as `4.4.0-r1`, or push a matching
`v4.4.0-r1` tag. The workflow uploads `RyukSign.ipa` to this repository's release and
updates `app-repo.json` on the default branch. The tag and manual release paths use
the standard `GITHUB_TOKEN` with `contents: write`; a separate personal token is not
required. Branch rules must allow the catalog commit.

RyukSign revisions are stable releases: `4.4.0 < 4.4.0-r1 < 4.4.0-r2 < 4.4.0-r10`.
The current project defaults are `MARKETING_VERSION=4.4.0` and `RYUKSIGN_REVISION=1`.
Apple's `CFBundleShortVersionString` stays numeric (`4.4.0`); the app and its extensions
store the revision separately in `RyukSignRevision`. The app displays and sends the
full version (`4.4.0-r1`) to the signing API. Legacy base releases remain supported:
a manual version such as `4.4.0` builds with revision `0`, and older apps with no
revision metadata display the base version. An empty workflow version uses the
project's base and revision. Local builds can override them with
`make MARKETING_VERSION=4.4.0 RYUKSIGN_REVISION=1 CURRENT_PROJECT_VERSION=1`.

The app checks releases in `miuirussia/RyukSign`. User-Agent settings are
available under **Settings → Sources → Network → User-Agent**, when adding a source
and from a source's context menu. The upstream editor supports a global default and
per-source overrides, including the **Feather** preset for iApps sources that return
a web page to unrecognized clients. Existing source overrides are preserved.

For server self-updates, configure the public HTTPS origin when patching or signing
RyukSign in iOS Patch Engine. The engine embeds `SelfUpdateConfig.plist` before
signing, including in subsequent server updates. Generate a signing API token in
your engine account and save it under **Settings → RyukSign Updates → API Token**.
The token stays in this device's Keychain, separately for each server. Each update
sends the release IPA URL and the selected local certificate, profile and password
to `POST /sign`; the token does not grant access to saved server certificates.
Interrupted waiting resumes the same job when you retry. Closing the update sheet
keeps the server job running; **Cancel Update** explicitly cancels it.

Run `sh scripts/test-self-update-server.sh` on macOS to check authentication,
request retries and resuming jobs without building the iOS app.
Run `sh scripts/test-release-version.sh`, `python3 scripts/tests/test_release_version.py`
and `python3 scripts/tests/test_update_repo.py` to check revision parsing, metadata,
IPA verification and release catalog ordering.

## Contributing

Read the [contribution guide](.github/CONTRIBUTING.md).

## Acknowledgements

- [faroukbmiled](https://github.com/faroukbmiled), author of upstream [RyukSign](https://github.com/faroukbmiled/RyukSign)

- [claration](https://github.com/claration), author of [Feather](https://github.com/claration/Feather)
- [idevice](https://github.com/jkcoxson/idevice), used to talk to `installd`
- [backloop.dev](https://backloop.dev/), localhost with a public SSL certificate
- [Vapor](https://github.com/vapor/vapor), HTTP server
- [Zsign](https://github.com/zhlynn/zsign), on-device signing
- [ElleKit](https://github.com/tealbathingsuit/ellekit), tweak injection
- [LiveContainer](https://github.com/LiveContainer/LiveContainer), fixes and help
- [Nuke](https://github.com/kean/Nuke), image caching
- [Asspp](https://github.com/Lakr233/Asspp), HTTP server reference
- [plistserver](https://github.com/nekohaxx/plistserver), hosted at https://api.palera.in

## License

[GPL-3.0](./LICENSE), the same license as Feather. The full source for every release is this repository. Contributions are licensed under GPL-3.0.

## Disclaimer

RyukSign is only distributed on this GitHub page. Copies hosted elsewhere may be malicious.
