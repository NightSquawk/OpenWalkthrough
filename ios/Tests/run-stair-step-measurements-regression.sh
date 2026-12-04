#!/bin/bash
set -euo pipefail
tests=$(cd -- "$(dirname -- "$0")" && pwd)
build=$(mktemp -d "${TMPDIR:-/tmp}/ow-stair-steps.XXXXXX")
trap 'rm -rf -- "$build"' EXIT
swiftc -warnings-as-errors "$tests/../Sources/StairEvidence.swift" "$tests/../Sources/StairStepMeasurements.swift" \
    "$tests/StairStepMeasurementsRegression.swift" -o "$build/test"
"$build/test"
