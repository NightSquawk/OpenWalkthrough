#!/bin/bash
set -euo pipefail

tests=$(cd -- "$(dirname -- "$0")" && pwd)
src="$tests/../Sources"
build=$(mktemp -d "${TMPDIR:-/tmp}/registered-photos.XXXXXXXX")
trap 'rm -rf -- "$build"' EXIT
sdk=$(xcrun --sdk macosx --show-sdk-path)
support="$sdk/System/iOSSupport"
sources=(RGBDKeyframe RegistrationRepairReport RegistrationLocation LiveRegistrationBoundary SavedRegistrationPoses
         SavedAlignmentPlan RoomPhotoCompiler SurfacePhotoAngles ModelNavigation PhotoRoomView
         FloorPlan RoomGeometry OBJFields SavedScan StairEvidence StairScanCapture StoreyPlanPage PlanEditor
         PropertyTour PropertyLocation ScanPreferences Inspections WalkthroughArea ConditionReview PhotoSpatialEvidence PhotoRoomHint
         AIPhotoSelection AIInspectionReview AIInspectionClient AIProxySettings ConnectionKeychain RefuseHTTPRedirects)
files=()
for source in "${sources[@]}"; do files+=("$src/$source.swift"); done
xcrun swiftc -sdk "$sdk" -target arm64-apple-ios18.0-macabi \
    -F "$support/System/Library/Frameworks" -L "$support/usr/lib" \
    "${files[@]}" "$tests/RegisteredPhotoRegression.swift" -o "$build/test"
mkdir "$build/home"
CFFIXED_USER_HOME="$build/home" "$build/test"
