#!/bin/sh
# Selects the newest installed Xcode with the given major version (CI helper).
set -eu
major="$1"
xcode=$(ls -d /Applications/Xcode_"$major"*.app 2>/dev/null | sort -V | tail -n 1 || true)
if [ -z "$xcode" ]; then
    echo "No Xcode $major found. Installed:" >&2
    ls -d /Applications/Xcode*.app >&2 || true
    exit 1
fi
sudo xcode-select -s "$xcode/Contents/Developer"
xcodebuild -version
swift --version
