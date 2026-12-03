#!/bin/bash
set -euo pipefail
tests=$(cd -- "$(dirname -- "$0")" && pwd)
src="$tests/../Sources"
build=$(mktemp -d "${TMPDIR:-/tmp}/ow-ceiling-measurements.XXXXXXXX")
trap 'rm -rf -- "$build"' EXIT
sdk=$(xcrun --sdk macosx --show-sdk-path)
support="$sdk/System/iOSSupport"
sources=(FloorPlan RoomGeometry RGBDKeyframe RoomPhotoCompiler OBJFields RegistrationRepairReport
         SavedRegistrationPoses RegistrationLocation LiveRegistrationBoundary ClassifiedCeilingSurfaces PlanCeilingMeasurements)
files=()
for source in "${sources[@]}"; do files+=("$src/$source.swift"); done
xcrun swiftc -O -warnings-as-errors -sdk "$sdk" -target arm64-apple-ios18.0-macabi \
    -F "$support/System/Library/Frameworks" -L "$support/usr/lib" \
    "${files[@]}" "$tests/PlanCeilingMeasurementsRegression.swift" -o "$build/test"
"$build/test" "$@"
xcrun --sdk macosx swiftc -O -warnings-as-errors "$src/ClassifiedCeilingSurfaces.swift" \
    "$tests/ClassifiedCeilingRegression.swift" -o "$build/classes"
"$build/classes"
