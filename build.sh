#!/bin/sh
# build.sh: mantraproduction.org Streamer Companion.app, swiftc straight, no Xcode. Runs ONLY on the GitHub runner
# (MANTRA_MANIFEST compile-on-github): the Mac downloads the release. The engine (vendor/ffmpeg, LGPL, with SRT) is made by
# tools/build_ffmpeg.sh before this and goes into Contents/Resources.
set -e
cd "$(dirname "$0")"
V=$(sed -n 's/^let VERSION = \([0-9]*\)/\1/p' app/App.swift)
NAME="mantraproduction.org Streamer Companion"
APP="build/$NAME.app"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macos14.2 -o "$APP/Contents/MacOS/StreamerCompanion" app/*.swift
[ -x "$APP/Contents/MacOS/StreamerCompanion" ] || { echo "the app did not build"; exit 1; }
[ -x vendor/ffmpeg ] && cp vendor/ffmpeg vendor/*_LICENSE_* "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>$NAME</string>
<key>CFBundleDisplayName</key><string>$NAME</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleIdentifier</key><string>org.mantraproduction.streamercompanion</string>
<key>CFBundleExecutable</key><string>StreamerCompanion</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$V</string>
<key>CFBundleVersion</key><string>$V</string>
<key>LSMinimumSystemVersion</key><string>14.2</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSCameraUsageDescription</key><string>The Streamer Companion streams the camera you choose (OBS Virtual Camera, NDI, a webcam) to your stream page.</string>
<key>NSMicrophoneUsageDescription</key><string>The Streamer Companion streams the sound input you choose (BlackHole, a microphone, an interface) to your stream page.</string>
<key>NSScreenCaptureUsageDescription</key><string>The Streamer Companion streams the screen or the application you choose to your stream page.</string>
<key>NSAudioCaptureUsageDescription</key><string>The Streamer Companion streams the sound of the application you choose to your stream page.</string>
</dict></plist>
PL
I=build/AppIcon.iconset; rm -rf $I
swift icon/make_icon.swift $I && iconutil -c icns $I -o "$APP/Contents/Resources/AppIcon.icns" || echo "icon skipped"
[ -f "$APP/Contents/Resources/ffmpeg" ] && codesign --force -s "${SIGN:-Mantra Apps}" "$APP/Contents/Resources/ffmpeg"
codesign --force -s "${SIGN:-Mantra Apps}" "$APP"
[ -n "$NO_INSTALL" ] && { echo "built $APP (v$V), not installed (NO_INSTALL)"; exit 0; }
echo "the Mac never builds: download the release (tools/install.sh)"; exit 1
