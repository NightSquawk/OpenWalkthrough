#!/bin/bash
set -euo pipefail
tests=$(cd -- "$(dirname -- "$0")" && pwd)
src="$tests/../Sources"
build=$(mktemp -d "${TMPDIR:-/tmp}/ow-photo-mesh-support.XXXXXX")
trap 'rm -rf -- "$build"' EXIT
xcrun --sdk macosx swiftc -O -warnings-as-errors "$src/RGBDKeyframe.swift" "$src/RoomPhotoCompiler.swift" \
    "$tests/PhotoMeshSupportRegression.swift" -o "$build/test"
"$build/test"
