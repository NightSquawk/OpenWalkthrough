#!/bin/bash
set -euo pipefail

tests=$(cd -- "$(dirname -- "$0")" && pwd)
src="$tests/../Sources"
build=$(mktemp -d "${TMPDIR:-/tmp}/lidar-walkthrough-test.XXXXXX")
trap 'rm -rf -- "$build"' EXIT
sdk=$(xcrun --sdk macosx --show-sdk-path)
support="$sdk/System/iOSSupport"
xcrun swiftc -warnings-as-errors "$src/WalkthroughArea.swift" "$tests/WalkthroughAreaRegression.swift" -o "$build/areas"
"$build/areas"
xcrun swiftc -warnings-as-errors -sdk "$sdk" -target arm64-apple-ios18.0-macabi \
    -F "$support/System/Library/Frameworks" -L "$support/usr/lib" \
    "$src/FloorPlan.swift" "$src/RoomGeometry.swift" "$src/SavedScan.swift" "$src/RegistrationLocation.swift" \
    "$src/StairEvidence.swift" "$src/LiveRegistrationBoundary.swift" "$src/StairScanCapture.swift" "$src/StoreyPlanPage.swift" \
    "$src/WalkthroughSegments.swift" "$src/WalkthroughArea.swift" "$src/VisitBuilding.swift" \
    "$tests/WalkthroughSegmentsRegression.swift" -o "$build/test"
mkdir "$build/home"
CFFIXED_USER_HOME="$build/home" "$build/test"
