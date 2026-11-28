#!/bin/bash
set -euo pipefail

test_dir=$(cd -- "$(dirname -- "$0")" && pwd)
source_dir="$test_dir/../Sources"
build_dir=$(mktemp -d "${TMPDIR:-/tmp}/lidar-coverage-regression.XXXXXX")
trap 'rm -rf -- "$build_dir"' EXIT

for suite in LiveCoverage PhotoGap CommittedPhotoView PhotoGapViewport; do
    xcrun --sdk macosx swiftc -O -warnings-as-errors \
        "$source_dir/LiveCoverage.swift" "$source_dir/PhotoGapEvidence.swift" \
        "$source_dir/CommittedPhotoView.swift" "$source_dir/PhotoGapOverlay.swift" \
        "$test_dir/${suite}Regression.swift" -o "$build_dir/$suite"
    "$build_dir/$suite"
done
