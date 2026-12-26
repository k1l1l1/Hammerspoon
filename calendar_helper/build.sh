#!/bin/sh
# CalendarHelper.app 빌드. 다시 빌드하면 macOS가 캘린더 권한을 다시 물을 수 있습니다.
set -eu
cd "$(dirname "$0")"
APP=CalendarHelper.app
mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/Info.plist"
swiftc -O -swift-version 5 -target "$(uname -m)-apple-macosx14.0" main.swift -o "$APP/Contents/MacOS/CalendarHelper"
codesign --force --sign - "$APP"
