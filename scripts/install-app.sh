#!/bin/bash
# Installs a built app into /Applications, replacing (and quitting) a running
# copy, then starts it. Run it on the Mac the app is for:
#   scripts/install-app.sh .build/bundles/Retarget.app            (sender)
#   scripts/install-app.sh "path/to/Retarget Receiver.app"        (receiver)
set -euo pipefail

source=${1%/}
[ -d "$source/Contents" ] || { echo "not an app bundle: $source" >&2; exit 1; }
name=$(basename "$source")
executable=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$source/Contents/Info.plist")
destination="/Applications/$name"

if pkill -x "$executable"; then sleep 1; fi
rm -rf "$destination"
ditto "$source" "$destination"
open "$destination"
echo "installed $destination"
