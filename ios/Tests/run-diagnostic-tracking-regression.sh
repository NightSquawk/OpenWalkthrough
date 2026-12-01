#!/bin/bash
set -euo pipefail
tests=$(cd -- "$(dirname -- "$0")" && pwd)
build=$(mktemp -d "${TMPDIR:-/tmp}/ow-diagnostic-tracking.XXXXXX")
trap 'rm -rf -- "$build"' EXIT
sdk=$(xcrun --sdk macosx --show-sdk-path)
support="$sdk/System/iOSSupport"
xcrun swiftc -O -warnings-as-errors -sdk "$sdk" -target arm64-apple-ios18.0-macabi \
    -F "$support/System/Library/Frameworks" -L "$support/usr/lib" \
    "$tests/../Sources/DiagnosticWallFits.swift" "$tests/../Sources/ScanDiagnostics.swift" "$tests/DiagnosticTrackingRegression.swift" -o "$build/test"
"$build/test" "$build/diagnostics"
xcrun swiftc -O -warnings-as-errors -sdk "$sdk" -target arm64-apple-ios18.0-macabi \
    -F "$support/System/Library/Frameworks" -L "$support/usr/lib" \
    "$tests/../Sources/SavedTrackingSummary.swift" "$tests/SavedTrackingSummaryRegression.swift" -o "$build/summary"
"$build/summary" "$build/diagnostics"
