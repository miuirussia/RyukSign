#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT HUP INT TERM
swiftc -swift-version 5 -parse-as-library \
    RyukSign/Utilities/RyukSignVersion.swift scripts/tests/ReleaseVersionTests.swift \
    -o "$test_dir/release-version-tests"
"$test_dir/release-version-tests"
