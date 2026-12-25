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

# The tests ask for leaving the app with "<bundle ID> <seconds>" in this file, as they can't do so themselves
REQUEST=/tmp/vlc-leave-app
rm -f "$REQUEST"
if [ "$ACTION" = test-without-building ]; then
    export TEST_RUNNER_CAN_LEAVE_APP=1
    while sleep 0.2; do
        [ -f "$REQUEST" ] || continue
        read -r APP_ID DURATION < "$REQUEST"
        rm -f "$REQUEST"
        xcrun simctl launch "$DEVICE" com.apple.Preferences || true
        sleep "$DURATION"
        xcrun simctl launch "$DEVICE" "$APP_ID" || true
    done > build/leave-app.log 2>&1 &
    HELPER=$!
    trap 'kill "$HELPER"' EXIT
fi

xcodebuild "$ACTION" -workspace VLC.xcworkspace -scheme VLC-iOS-Tests \
    -destination "platform=iOS Simulator,id=$DEVICE" \
    -derivedDataPath build/DerivedData -resultBundlePath build/Tests.xcresult \
    -clonedSourcePackagesDirPath SourcePackages -onlyUsePackageVersionsFromResolvedFile \
    -parallel-testing-enabled NO \
    CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= \
    COMPILER_INDEX_STORE_ENABLE=NO "$@" > "build/$ACTION.log" 2>&1
