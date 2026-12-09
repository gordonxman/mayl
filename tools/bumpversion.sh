#!/bin/bash
# Bumps the version before a push: yyyy.mm.build, where build counts every
# version ever made and never resets (a month's first is not .1). Written to
# the project file, the one place it lives (build.sh and Xcode fill it into
# Info.plist). Same scheme as Lumen.
set -euo pipefail
cd "$(dirname "$0")/.."
PBX=Mayl.xcodeproj/project.pbxproj
current="$(sed -n 's/^[[:space:]]*CURRENT_PROJECT_VERSION = \(.*\);$/\1/p' "$PBX" | head -1)"
build="${current##*.}"
if ! [[ "$build" =~ ^[0-9]+$ ]]; then
    echo "can't read the build number from CURRENT_PROJECT_VERSION = $current" >&2
    exit 1
fi
version="$(date +%Y.%m).$((build + 1))"
sed -i '' -E "s/(MARKETING_VERSION|CURRENT_PROJECT_VERSION) = [^;]*;/\1 = $version;/" "$PBX"
echo "$current -> $version"
