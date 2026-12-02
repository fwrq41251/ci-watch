#!/bin/sh
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app="$root/dist/CI Watch.app"
icon_work=$(mktemp -d)
trap 'rm -rf "$icon_work"' EXIT
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$icon_work/AppIcon.iconset"
swift "$root/MakeAppIcon.swift" "$icon_work/AppIcon.iconset"
iconutil -c icns "$icon_work/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"
cp "$root/Info.plist" "$app/Contents/Info.plist"
swiftc -O -target "$(uname -m)-apple-macosx13.0" \
    "$root/CIWatch.swift" "$root/NativeWorker.swift" -o "$app/Contents/MacOS/CIWatch"
codesign --force --sign - "$app"
printf '已构建：%s\n' "$app"
