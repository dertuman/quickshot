#!/bin/sh
set -e
if [ "$(uname -s)" != Darwin ]; then
    echo "QuickShot requires macOS and the Xcode Command Line Tools. For portable checks, run python3 -m unittest discover -s tests -p test_control_client.py" >&2
    exit 1
fi
cd "$(dirname "$0")"

APP=build/QuickShot.app
rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -swift-version 5 -o "$APP/Contents/MacOS/QuickShot" Sources/*.swift
cp bin/quickshotctl "$APP/Contents/Resources/quickshotctl"
cp Info.plist "$APP/Contents/Info.plist"
cp assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# A stable signing identity keeps the Screen Recording grant across rebuilds.
# Falls back to ad-hoc if no Apple Development certificate exists.
IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/{print $2; exit}')
codesign --force --sign "${IDENTITY:--}" "$APP"

echo "Built $APP"
