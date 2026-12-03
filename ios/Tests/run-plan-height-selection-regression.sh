#!/bin/bash
set -euo pipefail

tests=$(cd -- "$(dirname -- "$0")" && pwd)
src="$tests/../Sources"
build=$(mktemp -d "${TMPDIR:-/tmp}/ow-plan-height-picking.XXXXXXXX")
trap 'rm -rf -- "$build"' EXIT
sdk=$(xcrun --sdk macosx --show-sdk-path)
support="$sdk/System/iOSSupport"
# Compile the production saved-room section in the test file's scope. The live ARView
# renderer in the same shipping source uses ARKit APIs unavailable on Mac Catalyst.
awk '/^struct RoomShellView:/{shell=1} /^\/\/\/ Reads the capture session/{shell=0} shell' \
    "$src/RoomViewer.swift" > "$build/SavedShell.swift"
cat "$tests/PlanHeightSelectionRegression.swift" >> "$build/SavedShell.swift"
sources=(FloorPlan RoomGeometry ModelNavigation PhotoRoomView SurfacePhotoAngles RGBDKeyframe
         RegistrationLocation LiveRegistrationBoundary RegistrationRepairReport SavedRegistrationPoses
         RoomPhotoCompiler OBJFields ClassifiedCeilingSurfaces PlanCeilingMeasurements PlanHeightInspector)
files=()
for source in "${sources[@]}"; do files+=("$src/$source.swift"); done
xcrun swiftc -sdk "$sdk" -target arm64-apple-ios18.0-macabi \
    -F "$support/System/Library/Frameworks" -L "$support/usr/lib" \
    "${files[@]}" "$build/SavedShell.swift" -o "$build/test"
"$build/test"
