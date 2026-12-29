#!/bin/bash
# Makes everything one release needs, in .build/release/:
#   Retarget.dmg                            first install: both apps (no version:
#                                           the README links to the latest one)
#   sender/Retarget-<VERSION>.zip             what Sparkle downloads, and the
#   sender/retarget-sender.xml                appcast each app reads (named
#   receiver/Retarget-Receiver-<VERSION>.zip  after its SUFeedURL)
#   receiver/retarget-receiver.xml
# One folder per app: generate_appcast refuses two archives of the same
# version in one folder, even of different apps.
#
#   scripts/make-release.sh [DOWNLOAD_URL_PREFIX]
#
# The prefix is where the zips will be downloaded from, by default this
# version's GitHub release. A local test passes its own, e.g.
# http://127.0.0.1:8000/.
#
# Signs the updates with the Sparkle key in the login keychain (made once with
# generate_keys; a new Mac imports the backup with `generate_keys -f FILE`).
#
# Publishing is separate, see the command printed at the end. Attach all five
# files to one release that is not a prerelease: the apps read the appcasts
# through releases/latest/download/, which skips prereleases.
set -euo pipefail
cd "$(dirname "$0")/.."

version=$(tr -d '[:space:]' < VERSION)
bin=.build/artifacts/sparkle/Sparkle/bin

scripts/build-apps.sh
scripts/make-dmg.sh

out=.build/release
rm -rf "$out"
mkdir -p "$out"
mv .build/Retarget.dmg "$out/"
# Only this version's zip is in each folder, so each appcast lists just this
# version: the newest is all Sparkle needs.
feeds=()
for pair in "Retarget:sender" "Retarget Receiver:receiver"; do
    app=${pair%%:*}
    dir="$out/${pair##*:}"
    mkdir -p "$dir"
    # The feed is RELEASES/latest/download/NAME.xml (RELEASES as build-apps.sh
    # has it), and this version's zip will be in RELEASES/download/TAG/.
    feed=$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' ".build/bundles/$app.app/Contents/Info.plist")
    feeds+=("$feed")
    prefix=${1:-${feed%/latest/download/*}/download/v$version/}
    codesign --verify --deep --strict ".build/bundles/$app.app"
    ditto -c -k --keepParent ".build/bundles/$app.app" "$dir/${app// /-}-$version.zip"
    "$bin/generate_appcast" --download-url-prefix "$prefix" "$dir"
    # With a key that is not the app's it only warns, and leaves the signature out.
    grep -q 'sparkle:edSignature=' "$dir"/*.xml || {
        echo "$dir: the update is not signed: the Sparkle key in your keychain is not the one in scripts/build-apps.sh" >&2
        exit 1
    }
done
ls -R "$out"

echo
echo "To publish (after checking the apps):"
echo "  gh release create v$version $out/Retarget.dmg $out/sender/* $out/receiver/* --title \"Retarget $version\""
echo "Then check that both appcasts are served:"
for feed in "${feeds[@]}"; do echo "  curl -sIL $feed | grep -i '^HTTP'"; done
