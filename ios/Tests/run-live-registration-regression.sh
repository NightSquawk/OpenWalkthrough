#!/bin/bash
set -euo pipefail
tests=$(cd -- "$(dirname -- "$0")" && pwd)
src="$tests/../Sources"
build=$(mktemp -d "${TMPDIR:-/tmp}/ow-live-registration.XXXXXX")
trap 'rm -rf -- "$build"' EXIT
xcrun --sdk macosx swiftc -O -warnings-as-errors "$src/RGBDKeyframe.swift" \
    "$src/LiveRegistrationBoundary.swift" "$src/LiveRegistrationGuard.swift" "$tests/LiveRegistrationRegression.swift" -o "$build/test"
"$build/test"
mkdir "$build/interrupted"
code=0
"$build/test" --terminate-during-fit "$build/interrupted" || code=$?
[[ $code == 81 ]]
"$build/test" --reopen "$build/interrupted"
