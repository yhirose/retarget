#!/bin/bash
# Packs the apps built by scripts/build-apps.sh into .build/Retarget.dmg,
# with a link to /Applications so both can be dragged in.
#
# Refuses ad-hoc signed apps: a release must be signed with the certificate
# from scripts/make-signing-cert.sh, or users would have to grant the
# permissions again after every update.
set -euo pipefail
cd "$(dirname "$0")/.."

version=$(tr -d '[:space:]' < VERSION)
apps=(".build/bundles/Retarget.app" ".build/bundles/Retarget Receiver.app")

for app in "${apps[@]}"; do
    [ -d "$app" ] || { echo "missing $app; run scripts/build-apps.sh" >&2; exit 1; }
    built=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
    [ "$built" = "$version" ] || { echo "$app is $built, VERSION is $version; run scripts/build-apps.sh" >&2; exit 1; }
    signature=$(codesign -dvv "$app" 2>&1)
    [[ $signature == *$'\nAuthority='* ]] || { echo "$app is ad-hoc signed; run scripts/make-signing-cert.sh, then scripts/build-apps.sh" >&2; exit 1; }
done

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
for app in "${apps[@]}"; do ditto "$app" "$stage/$(basename "$app")"; done
ln -s /Applications "$stage/Applications"

dmg=".build/Retarget.dmg"
hdiutil create -quiet -ov -volname "Retarget $version" -srcfolder "$stage" -format UDZO "$dmg"
echo "built $dmg"
