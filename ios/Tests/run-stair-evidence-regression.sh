#!/bin/bash
set -euo pipefail
tests=$(cd -- "$(dirname -- "$0")" && pwd)
build=$(mktemp -d "${TMPDIR:-/tmp}/ow-stair-evidence.XXXXXX")
trap 'rm -rf -- "$build"' EXIT
swiftc -O -warnings-as-errors "$tests/../Sources/StairEvidence.swift" "$tests/StairEvidenceRegression.swift" -o "$build/test"
"$build/test"
