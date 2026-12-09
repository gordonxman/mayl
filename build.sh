#!/bin/zsh
# Builds build/Mayl.app from Mayl.xcodeproj (the same project you open in Xcode).
#   ./build.sh          Mac app -> build/Mayl.app
#   ./build.sh ios      also checks the iPhone build compiles (simulator, unsigned)
set -euo pipefail
cd "${0:A:h}"
# The version lives only in the project file (yyyy.mm.build; tools/bumpversion.sh before every push).
VERSION="$(sed -n 's/^[[:space:]]*MARKETING_VERSION = \(.*\);$/\1/p' Mayl.xcodeproj/project.pbxproj | head -1)"
DERIVED=build/DerivedData

xcodebuild -project Mayl.xcodeproj -scheme Mayl -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath "$DERIVED" \
  -allowProvisioningUpdates \
  -quiet build

rm -rf build/Mayl.app
ditto "$DERIVED/Build/Products/Release/Mayl.app" build/Mayl.app
echo "Built $PWD/build/Mayl.app (version $VERSION)"

if [[ "${1:-}" == "ios" ]]; then
  xcodebuild -project Mayl.xcodeproj -scheme Mayl -configuration Debug \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$DERIVED" \
    CODE_SIGNING_ALLOWED=NO -quiet build
  echo "iOS build OK"
fi
