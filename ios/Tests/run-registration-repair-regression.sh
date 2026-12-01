#!/bin/bash
set -euo pipefail
tests=$(cd -- "$(dirname -- "$0")" && pwd)
src="$tests/../Sources"
build=$(mktemp -d "${TMPDIR:-/tmp}/ow-registration-repair.XXXXXX")
trap 'rm -rf -- "$build"' EXIT
xcrun --sdk macosx swiftc -O -warnings-as-errors "$src/RGBDKeyframe.swift" "$src/RoomPhotoCompiler.swift" \
    "$src/RegistrationLocation.swift" "$src/OBJFields.swift" "$src/LiveRegistrationBoundary.swift" "$src"/RegistrationMotion*.swift \
    "$src"/RegistrationRepair*.swift "$tests/RegistrationRepairRegression.swift" -o "$build/regression"
"$build/regression"
