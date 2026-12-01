#!/bin/bash
set -euo pipefail
tests=$(cd -- "$(dirname -- "$0")" && pwd)
src="$tests/../Sources"
build=$(mktemp -d "${TMPDIR:-/tmp}/ow-registration-walls.XXXXXX")
trap 'rm -rf -- "$build"' EXIT
sdk=$(xcrun --sdk macosx --show-sdk-path)
support="$sdk/System/iOSSupport"
xcrun swiftc -O -warnings-as-errors -sdk "$sdk" -target arm64-apple-ios18.0-macabi \
    -F "$support/System/Library/Frameworks" -L "$support/usr/lib" \
    "$src/FloorPlan.swift" "$src/RoomGeometry.swift" "$src/OBJFields.swift" "$src/WallRescanAnalysis.swift" \
    "$src/RGBDKeyframe.swift" "$src/RoomPhotoCompiler.swift" "$src/RegistrationWalls.swift" \
    "$src/RegistrationLocation.swift" "$src/LiveRegistrationBoundary.swift" "$src"/RegistrationMotion*.swift "$src"/RegistrationRepair*.swift \
    "$tests/RegistrationWallsRegression.swift" -o "$build/regression"
"$build/regression" "$@"
