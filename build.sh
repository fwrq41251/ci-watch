#!/bin/sh
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app="$root/dist/CI Watch.app"
mkdir -p "$app/Contents/MacOS"
cp "$root/Info.plist" "$app/Contents/Info.plist"
swiftc -O -target "$(uname -m)-apple-macosx13.0" \
    "$root/CIWatch.swift" "$root/NativeWorker.swift" -o "$app/Contents/MacOS/CIWatch"
codesign --force --sign - "$app"
printf '已构建：%s\n' "$app"
