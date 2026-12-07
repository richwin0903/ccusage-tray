#!/bin/sh
set -eu
project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
test_dir=$(mktemp -d "${TMPDIR:-/tmp}/ccusage-compat-test.XXXXXX")
trap 'rm -rf "$test_dir"' EXIT HUP INT TERM
: "${CCUSAGE_TEST_BIN:=$(command -v ccusage)}"
export CCUSAGE_TEST_BIN
xcrun swiftc -module-cache-path "$test_dir/module-cache" \
  "$project_dir/Sources/CCUsageMenuBar/ClaudeUsageCompatibility.swift" \
  "$project_dir/Tests/CCUsageMenuBarTests/ClaudeUsageCompatibilityTests.swift" \
  -o "$test_dir/regression-tests"
"$test_dir/regression-tests"
