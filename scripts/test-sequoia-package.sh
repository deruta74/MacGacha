#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
set -euo pipefail

case "${1:-}" in
  prepare)
    products_dir="$2"
    payload_dir="$3"
    mac_platform="$(xcrun --sdk macosx --show-sdk-platform-path)/Developer"
    swift_compiler="$(xcrun --find swiftc)"
    test_helper="${swift_compiler%/bin/*}/libexec/swift/pm/swiftpm-testing-helper"

    mkdir -p "$payload_dir/Products" "$payload_dir/Frameworks" "$payload_dir/Libraries"
    for product in "$products_dir/"*.xctest "$products_dir/"*.bundle "$products_dir/CrashHarness"; do
      ditto "$product" "$payload_dir/Products/$(basename "$product")"
    done
    ditto "$test_helper" "$payload_dir/Products/swiftpm-testing-helper"

    # The bundles link Xcode's test libraries. Keep the versions that built them
    # together so the Sequoia runner can use its system Swift and Apple frameworks.
    for framework in Testing XCTest XCUIAutomation; do
      ditto "$mac_platform/Library/Frameworks/$framework.framework" "$payload_dir/Frameworks/$framework.framework"
    done
    for framework in "$mac_platform/Library/Frameworks/"_Testing_*.framework; do
      ditto "$framework" "$payload_dir/Frameworks/$(basename "$framework")"
    done
    for framework in XCTestCore XCTestSupport XCTAutomationSupport XCUnit; do
      ditto "$mac_platform/Library/PrivateFrameworks/$framework.framework" "$payload_dir/Frameworks/$framework.framework"
    done
    for library in lib_TestingInterop.dylib libXCTestSwiftSupport.dylib; do
      ditto "$mac_platform/usr/lib/$library" "$payload_dir/Libraries/$library"
    done
    ;;
  run)
    payload_dir="$(cd "$2" && pwd)"
    shift 2
    export DYLD_FRAMEWORK_PATH="$payload_dir/Frameworks"
    export DYLD_LIBRARY_PATH="$payload_dir/Libraries"
    export PACKAGE_RESOURCE_BUNDLE_PATH="$payload_dir/Products"
    result=0
    for bundle in "$payload_dir/Products/"*.xctest; do
      name="$(basename "$bundle" .xctest)"
      printf '\n%s\n' "$name"
      "$payload_dir/Products/swiftpm-testing-helper" \
        --test-bundle-path "$bundle/Contents/MacOS/$name" --testing-library swift-testing "$@" || result=1
    done
    exit "$result"
    ;;
  *)
    echo 'Usage: test-sequoia-package.sh prepare PRODUCTS PAYLOAD | run PAYLOAD [SWIFT TESTING ARGUMENTS]' >&2
    exit 2
    ;;
esac
