#!/bin/bash
set -euo pipefail
tests=$(cd -- "$(dirname -- "$0")" && pwd)
src="$tests/../Sources"
build=$(mktemp -d "${TMPDIR:-/tmp}/ow-motion-test.XXXXXX")
trap 'rm -rf -- "$build"' EXIT
sources=("$src/RGBDKeyframe.swift" "$src/RoomPhotoCompiler.swift" "$src/RegistrationMotionFeatures.swift" "$src/RegistrationMotion.swift")
xcrun --sdk macosx swiftc -O -warnings-as-errors "${sources[@]}" "$tests/RegistrationMotionRegression.swift" -o "$build/test"
"$build/test"
