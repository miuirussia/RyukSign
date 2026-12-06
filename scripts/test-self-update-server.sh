#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
work_dir=$(mktemp -d)
trap 'rm -rf "$work_dir"' EXIT HUP INT TERM
swiftc -swift-version 5 -parse-as-library \
    RyukSign/Backend/Observable/SelfUpdateServerClient.swift \
    RyukSign/Backend/Observable/SelfUpdateInstallWait.swift \
    scripts/tests/self_update_lifecycle.swift \
    scripts/tests/self_update_server.swift -o "$work_dir/self-update-tests"
"$work_dir/self-update-tests"
