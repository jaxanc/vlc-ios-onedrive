#!/bin/bash
# Runs the unit and playback tests on a simulated iPhone.
# Usage: test.sh build-for-testing|test-without-building [other xcodebuild options]
# NAME sets the name of the log and of the results, if it is run more than once.
set -euo pipefail

ACTION="$1"
shift
NAME="${NAME:-$ACTION}"
mkdir -p build
rm -rf "build/$NAME.xcresult"

DEVICE=$(xcrun simctl list devices available | sed -nE 's/^ +iPhone [^(]*(\([^)]*\) )?\(([0-9A-F-]{36})\).*/\2/p' | head -1)
echo "Simulator: $(xcrun simctl list devices | grep "$DEVICE")"

# The tests ask for leaving the app with "<bundle ID> <seconds>" in this file, as they can't do so themselves
REQUEST=/tmp/vlc-leave-app
rm -f "$REQUEST"
if [ "$ACTION" = test-without-building ]; then
    export TEST_RUNNER_CAN_LEAVE_APP=1
    # The first launch of the other app takes long
    xcrun simctl bootstatus "$DEVICE" -b
    xcrun simctl launch "$DEVICE" com.apple.Preferences
    while sleep 0.2; do
        [ -f "$REQUEST" ] || continue
        read -r APP_ID DURATION < "$REQUEST"
        rm -f "$REQUEST"
        xcrun simctl launch "$DEVICE" com.apple.Preferences || true
        sleep "$DURATION"
        xcrun simctl launch "$DEVICE" "$APP_ID" || true
    done > "build/$NAME-leave-app.log" 2>&1 &
    HELPER=$!
    trap 'kill "$HELPER"' EXIT
fi

xcodebuild "$ACTION" -workspace VLC.xcworkspace -scheme VLC-iOS-Tests \
    -destination "platform=iOS Simulator,id=$DEVICE" \
    -derivedDataPath build/DerivedData -resultBundlePath "build/$NAME.xcresult" \
    -clonedSourcePackagesDirPath SourcePackages -onlyUsePackageVersionsFromResolvedFile \
    -parallel-testing-enabled NO \
    -test-timeouts-enabled YES -default-test-execution-time-allowance 300 \
    CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= \
    COMPILER_INDEX_STORE_ENABLE=NO "$@" > "build/$NAME.log" 2>&1
