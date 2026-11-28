#!/bin/bash
set -euo pipefail
project=$(cd -- "$(dirname -- "$0")/.." && pwd)
cd "$project"
build=$(mktemp -d "${TMPDIR:-/tmp}/ai-connection.XXXXXXXX")
trap 'rm -rf -- "$build"' EXIT
client=(Sources/RefuseHTTPRedirects.swift Sources/AIInspectionClient.swift)
xcrun swiftc "${client[@]}" Tests/AIInspectionClientRegression.swift -o "$build/client"
"$build/client"
sdk=$(xcrun --sdk macosx --show-sdk-path)
support="$sdk/System/iOSSupport"
xcrun swiftc -sdk "$sdk" -target arm64-apple-ios18.0-macabi -F "$support/System/Library/Frameworks" \
    -L "$support/usr/lib" "${client[@]}" Sources/ConnectionKeychain.swift Sources/AIProxySettings.swift \
    Tests/AIProxySettingsRegression.swift -o "$build/settings"
"$build/settings"
