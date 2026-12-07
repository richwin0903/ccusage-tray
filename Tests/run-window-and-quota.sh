#!/bin/sh
set -eu
project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
test_dir=$(mktemp -d "${TMPDIR:-/tmp}/ccusage-window-quota-test.XXXXXX")
trap 'rm -rf "$test_dir"' EXIT HUP INT TERM
module_cache_dir=${SWIFT_MODULE_CACHE_PATH:-"$project_dir/.build/window-quota-test-module-cache"}
mkdir -p "$module_cache_dir"
xcrun swiftc -swift-version 6 -module-cache-path "$module_cache_dir" \
  "$project_dir/Sources/CCUsageMenuBar/AutomaticPricing.swift" \
  "$project_dir/Sources/CCUsageMenuBar/AntigravityUsage.swift" \
  "$project_dir/Sources/CCUsageMenuBar/QuotaUsage.swift" \
  "$project_dir/Sources/CCUsageMenuBar/RecentWindowUsage.swift" \
  "$project_dir/Tests/CCUsageMenuBarTests/WindowAndQuotaTests.swift" \
  -o "$test_dir/window-quota-tests"
"$test_dir/window-quota-tests"
