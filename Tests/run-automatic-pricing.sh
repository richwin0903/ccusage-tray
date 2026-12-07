#!/bin/sh
set -eu
project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
test_dir=$(mktemp -d "${TMPDIR:-/tmp}/ccusage-pricing-test.XXXXXX")
trap 'rm -rf "$test_dir"' EXIT HUP INT TERM
if [ -z "${CCUSAGE_TEST_BIN:-}" ]; then
  CCUSAGE_TEST_BIN=$(command -v ccusage || true)
fi
export CCUSAGE_TEST_BIN
module_cache_dir=${SWIFT_MODULE_CACHE_PATH:-"$project_dir/.build/pricing-test-module-cache"}
mkdir -p "$module_cache_dir"
xcrun swiftc -swift-version 6 -module-cache-path "$module_cache_dir" \
  "$project_dir/Sources/CCUsageMenuBar/AutomaticPricing.swift" \
  "$project_dir/Tests/CCUsageMenuBarTests/AutomaticPricingTests.swift" \
  -o "$test_dir/pricing-tests"
"$test_dir/pricing-tests"
