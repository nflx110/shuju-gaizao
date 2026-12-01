#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
output="${1:-$PWD/dist}"
mkdir -p "$output"
output="$(cd "$output" && pwd)"
app="$output/DeviceCapture.app"
if [[ -e "$app" ]]; then
    printf '输出路径已有应用：%s\n请选择另一个输出目录。\n' "$app" >&2
    exit 1
fi

build="$(mktemp -d "$output/.device-capture.XXXXXXXX")"
trap 'rm -rf "$build"' EXIT
bundle="$build/DeviceCapture.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
install -m 644 Info.plist "$bundle/Contents/Info.plist"
install -m 755 capture.sh "$bundle/Contents/Resources/capture.sh"
arch="$(uname -m)"
xcrun swiftc -swift-version 5 -O -target "${arch}-apple-macos13.0" \
    -module-cache-path "$build/module-cache" \
    DeviceCapture.swift -o "$bundle/Contents/MacOS/DeviceCapture"
codesign --force --sign - --timestamp=none "$bundle"
codesign --verify --deep --strict "$bundle"
mv "$bundle" "$app"
printf '已构建：%s\n' "$app"
