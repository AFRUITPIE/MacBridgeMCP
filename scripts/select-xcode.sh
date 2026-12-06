#!/bin/sh
# Selects the newest installed Xcode with the given major version (CI helper).
# Runners name most copies Xcode_<version>.app, but the default copy is plain
# Xcode.app, so every copy's version is read from its Info.plist.
set -eu
major="$1"
best=""
best_version=""
for app in /Applications/Xcode*.app; do
    version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$app/Contents/Info.plist" 2>/dev/null || true)
    case "$version" in
        "$major" | "$major".*)
            if [ -z "$best_version" ] || [ "$(printf '%s\n%s\n' "$best_version" "$version" | sort -V | tail -n 1)" = "$version" ]; then
                best="$app"
                best_version="$version"
            fi
            ;;
    esac
done
if [ -z "$best" ]; then
    echo "No Xcode $major found. Installed:" >&2
    for app in /Applications/Xcode*.app; do
        echo "$app $(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$app/Contents/Info.plist" 2>/dev/null || true)" >&2
    done
    exit 1
fi
sudo xcode-select -s "$best/Contents/Developer"
xcodebuild -version
swift --version
