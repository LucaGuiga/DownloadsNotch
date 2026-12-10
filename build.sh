#!/bin/zsh
set -e
cd "$(dirname "$0")"
APP="build/Downloads Notch.app"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS"
swiftc -O -swift-version 5 main.swift -o "$APP/Contents/MacOS/DownloadsNotch" -framework AppKit -framework SwiftUI -framework CoreWLAN -framework CoreLocation -framework Carbon -framework EventKit
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Downloads Notch</string>
<key>CFBundleIdentifier</key><string>local.downloadsnotch</string>
<key>CFBundleExecutable</key><string>DownloadsNotch</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>NSDownloadsFolderUsageDescription</key><string>Shows the files in your Downloads folder.</string>
<key>NSDesktopFolderUsageDescription</key><string>Copies files you drop on the notch into Downloads.</string>
<key>NSLocationUsageDescription</key><string>macOS only shows the Wi-Fi network name to apps with Location access. Used for the Wi-Fi stat only.</string>
<key>NSLocationWhenInUseUsageDescription</key><string>macOS only shows the Wi-Fi network name to apps with Location access. Used for the Wi-Fi stat only.</string>
<key>NSCalendarsFullAccessUsageDescription</key><string>Shows your classes and due dates in the to do panel.</string>
<key>NSDocumentsFolderUsageDescription</key><string>Copies files you drop on the notch into Downloads.</string>
</dict></plist>
PLIST
codesign --force -s - "$APP"
echo built
