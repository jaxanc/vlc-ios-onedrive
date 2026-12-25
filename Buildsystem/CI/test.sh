#!/bin/bash
# Runs the unit and playback tests on a simulated iPhone.
# Usage: test.sh build-for-testing|test-without-building [other xcodebuild options]
set -euo pipefail

ACTION="$1"
shift
mkdir -p build
rm -rf build/Tests.xcresult

DEVICE=$(xcrun simctl list devices available | sed -nE 's/^ +iPhone [^(]*(\([^)]*\) )?\(([0-9A-F-]{36})\).*/\2/p' | head -1)
echo "Simulator: $(xcrun simctl list devices | grep "$DEVICE")"

xcodebuild "$ACTION" -workspace VLC.xcworkspace -scheme VLC-iOS-Tests \
    -destination "platform=iOS Simulator,id=$DEVICE" \
    -derivedDataPath build/DerivedData -resultBundlePath build/Tests.xcresult \
    -clonedSourcePackagesDirPath SourcePackages -onlyUsePackageVersionsFromResolvedFile \
    -parallel-testing-enabled NO \
    CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= \
    COMPILER_INDEX_STORE_ENABLE=NO "$@" > "build/$ACTION.log" 2>&1
