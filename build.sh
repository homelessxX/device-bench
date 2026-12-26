#!/bin/bash
set -e
cd "$(dirname "$0")"
APP="Device Bench.app/Contents"
mkdir -p "$APP/MacOS"
xcrun swiftc -parse-as-library -O DeviceBench.swift -o "$APP/MacOS/DeviceBench"
cat > "$APP/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Device Bench</string>
<key>CFBundleIdentifier</key><string>local.devicebench.swift</string>
<key>CFBundleExecutable</key><string>DeviceBench</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
P
codesign --force -s - "Device Bench.app"
echo "Built Device Bench.app in $(pwd)"
open .
