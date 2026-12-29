#!/bin/bash
# Builds the two apps (universal) into .build/bundles/:
#   Retarget.app            sender, a menu bar app for the Mac you work on
#   Retarget Receiver.app   receiver, for the Mac whose screen is borrowed
# Both carry the version in VERSION (x.y: y for fixes, x for visible changes).
# The receiver must be an app to get a window session when started with
# `open`, including from an SSH session on the receiving Mac.
#
# Both use the icon in Resources/AppIcon.icns, drawn by scripts/make-icon.swift
# (rerun that after changing the drawing; the .icns is kept in the repository).
#
# Signing: with the certificate from scripts/make-signing-cert.sh, so macOS
# keeps the apps' permissions across new builds; otherwise ad-hoc.
#
# Updates: each app embeds Sparkle (Contents/Frameworks) and finds its updates
# at the feed below, one appcast per app, attached to the latest GitHub release
# by scripts/make-release.sh. An update is accepted when it is signed with the
# Sparkle key whose public half is below, or with the same certificate as the
# installed app; releases are signed with both.
set -euo pipefail
cd "$(dirname "$0")/.."

cert="Retarget Local Signing"  # made by scripts/make-signing-cert.sh
# By hash: the certificate is self-signed and untrusted, and codesign only
# looks untrusted identities up by hash, not by name.
identity=$(security find-identity -p codesigning | awk -v name="\"$cert\"" 'index($0, name) {print $2; exit}')
if [ -n "$identity" ]; then
    echo "signing with \"$cert\""
else
    identity=-
    echo "signing ad-hoc (run scripts/make-signing-cert.sh to keep permissions across builds)"
fi

# The public half of the key `generate_keys` keeps in the login keychain.
# A fork that publishes its own releases changes this and the feed.
sparkle_public_key="THfqei/eKRzIYOGmDd7jvFzQLQd4goOsrgCmUIgkqj0="
feed="https://github.com/yhirose/retarget/releases/latest/download"

version=$(tr -d '[:space:]' < VERSION)
[[ $version =~ ^[0-9]+\.[0-9]+$ ]] || { echo "VERSION must be x.y, not '$version'" >&2; exit 1; }

# The rpath finds Sparkle in Contents/Frameworks (a universal build adds none).
rpath=(-Xlinker -rpath -Xlinker @executable_path/../Frameworks)
swift build -c release --arch arm64 --arch x86_64 "${rpath[@]}" --product retarget-sender
swift build -c release --arch arm64 --arch x86_64 "${rpath[@]}" --product retarget-receiver
products=.build/apple/Products/Release

# make_app NAME EXECUTABLE BUNDLE_ID EXTRA_PLIST_KEYS (its appcast is EXECUTABLE.xml)
make_app() {
    local app=".build/bundles/$1.app"
    rm -rf "$app"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Frameworks"
    cp "$products/$2" "$app/Contents/MacOS/"
    cp Resources/AppIcon.icns "$app/Contents/Resources/"
    # Both licenses ask for their notice in every copy.
    cp LICENSE "$app/Contents/Resources/LICENSE.txt"
    cp .build/artifacts/sparkle/Sparkle/LICENSE "$app/Contents/Resources/Sparkle-LICENSE.txt"
    # ditto keeps the framework's symlinks. Its XPC services are only for
    # sandboxed apps; without them the framework is signed again, inside out
    # and without --deep, as Sparkle's documentation says.
    local sparkle="$app/Contents/Frameworks/Sparkle.framework"
    ditto "$products/Sparkle.framework" "$sparkle"
    rm -rf "$sparkle/Versions/B/XPCServices" "$sparkle/XPCServices"
    codesign --force --sign "$identity" "$sparkle/Versions/B/Autoupdate"
    codesign --force --sign "$identity" "$sparkle/Versions/B/Updater.app"
    codesign --force --sign "$identity" "$sparkle"
    cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>$3</string>
    <key>CFBundleName</key><string>$1</string>
    <key>CFBundleExecutable</key><string>$2</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleVersion</key><string>$version</string>
    <key>CFBundleShortVersionString</key><string>$version</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSBonjourServices</key><array><string>_retarget._tcp</string></array>
    <key>NSLocalNetworkUsageDescription</key><string>Retarget finds the other Mac and sends the screen over the Thunderbolt Bridge.</string>
    <key>SUFeedURL</key><string>$feed/$2.xml</string>
    <key>SUPublicEDKey</key><string>$sparkle_public_key</string>
    <key>SUEnableAutomaticChecks</key><true/>
    <key>SUAutomaticallyUpdate</key><false/>
    <key>SUAllowsAutomaticUpdates</key><false/>
    $4
</dict>
</plist>
EOF
    codesign --force --sign "$identity" "$app"
    echo "built $app"
}

make_app Retarget retarget-sender io.github.yhirose.retarget.sender "<key>LSUIElement</key><true/>"
# LSMinimumSystemVersion must stay 13.0: generate_appcast copies it into the
# appcast, and a higher one would stop offering updates to the iMac 2017.
make_app "Retarget Receiver" retarget-receiver io.github.yhirose.retarget.receiver ""
