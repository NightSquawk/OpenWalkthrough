#!/bin/bash
set -euo pipefail

if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
    echo "Run on an Apple silicon Mac with Xcode selected." >&2
    exit 1
fi

test_dir=$(cd -- "$(dirname -- "$0")" && pwd)
source_dir="$test_dir/../Sources"
build_dir=$(mktemp -d "${TMPDIR:-/tmp}/lidar-floor-regression.XXXXXX")
trap 'rm -rf -- "$build_dir"' EXIT

sdk=$(xcrun --sdk macosx --show-sdk-path)
support="$sdk/System/iOSSupport"
sources=("$source_dir/FloorPlan.swift" "$source_dir/RoomGeometry.swift" "$source_dir/SavedScan.swift" "$source_dir/RegistrationLocation.swift")
sources+=("$source_dir/StairEvidence.swift" "$source_dir/LiveRegistrationBoundary.swift" "$source_dir/StairScanCapture.swift" "$source_dir/StoreyPlanPage.swift")
for renderer in "$source_dir"/Floor*.swift; do
    if [[ "$renderer" != "$source_dir/FloorPlan.swift" ]]; then
        sources+=("$renderer")
    fi
done

compile=(xcrun swiftc -sdk "$sdk" -target arm64-apple-ios18.0-macabi
         -F "$support/System/Library/Frameworks" -L "$support/usr/lib")
"${compile[@]}" "${sources[@]}" "$test_dir/FloorRegression.swift" -o "$build_dir/floor-regression"
"$build_dir/floor-regression" "$@"

"${compile[@]}" "${sources[@]}" "$source_dir/WalkthroughMiniMap.swift" "$test_dir/StoreyPlanRenderingRegression.swift" \
    -o "$build_dir/storey-rendering"
"$build_dir/storey-rendering"

"${compile[@]}" "${sources[@]}" "$test_dir/StairCaptureRegression.swift" -o "$build_dir/stair-capture"
"$build_dir/stair-capture"

sources+=("$source_dir/PlanEditor.swift")
"${compile[@]}" "${sources[@]}" "$test_dir/PlanEditorRegression.swift" -o "$build_dir/plan-editor"
"$build_dir/plan-editor"

"${compile[@]}" "${sources[@]}" "$test_dir/FloorFixtureRegression.swift" -o "$build_dir/fixtures"
"$build_dir/fixtures"

"${compile[@]}" "${sources[@]}" "$source_dir/DimensionChecks.swift" \
    "$source_dir/OBJFields.swift" "$source_dir/WallRescanAnalysis.swift" "$source_dir/SavedWallReview.swift" \
    "$test_dir/EditedPlanExportRegression.swift" -o "$build_dir/edited-export"
"$build_dir/edited-export"

"${compile[@]}" "${sources[@]}" "$source_dir/OBJFields.swift" "$source_dir/WallRescanAnalysis.swift" \
    "$source_dir/RGBDKeyframe.swift" "$source_dir/RegistrationRepairReport.swift" \
    "$source_dir/SavedWallReview.swift" "$source_dir/SavedAlignmentPlan.swift" "$source_dir/SavedFloorMaps.swift" \
    "$test_dir/SavedFloorMapsRegression.swift" -o "$build_dir/saved-floor-maps"
"$build_dir/saved-floor-maps"
