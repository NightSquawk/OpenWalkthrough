#!/bin/bash
set -euo pipefail
tests=$(cd -- "$(dirname -- "$0")" && pwd)
src="$tests/../Sources"
build=$(mktemp -d "${TMPDIR:-/tmp}/ow-registration-pipeline.XXXXXX")
trap 'rm -rf -- "$build"' EXIT
sdk=$(xcrun --sdk macosx --show-sdk-path)
support="$sdk/System/iOSSupport"
names=(
    RGBDKeyframe RoomPhotoCompiler RegistrationMotionFeatures RegistrationMotion
    RegistrationRepairReport RegistrationRepairGeometry RegistrationRepairRevisits RegistrationRepair RegistrationWalls
    SavedRegistrationPoses RegistrationLocation LiveRegistrationBoundary SavedAlignmentPlan ScanAlignmentProcessing
    FloorPlan RoomGeometry OBJFields WallRescanAnalysis SavedScan SavedFloorMaps SavedWallReview
    StairEvidence StairScanCapture StoreyPlanPage PlanEditor
)
sources=()
for name in "${names[@]}"; do
    sources+=("$src/$name.swift")
done
xcrun swiftc -O -warnings-as-errors -sdk "$sdk" -target arm64-apple-ios18.0-macabi \
    -F "$support/System/Library/Frameworks" -L "$support/usr/lib" "${sources[@]}" "$tests/RegistrationPipelineRegression.swift" -o "$build/test"
mkdir "$build/home"
CFFIXED_USER_HOME="$build/home" "$build/test" "$@"
