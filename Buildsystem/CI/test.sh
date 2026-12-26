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

# The first iPhone with the newest iOS. The iOS 27.0 simulator overloads GitHub's Macs (actions/runner-images#15553).
SIMULATOR=$(xcrun simctl list devices available | awk '
    /^-- /             { version = ($2 == "iOS") ? $3 : ""; next }
    version == ""      { next }
    /^ +iPhone Duo/    { next }
    /^ +iPhone /       { if (!seen[version]++) print version "\t" $0 }' | sort -t. -k1,1n -k2,2n | tail -1)
DEVICE=$(echo "$SIMULATOR" | grep -oE '[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}')
echo "Simulator: iOS $SIMULATOR"

# The tests ask for leaving the app with "<bundle ID> <seconds>" in this file, as they can't do so themselves
REQUEST=/tmp/vlc-leave-app
rm -f "$REQUEST"
if [ "$ACTION" = test-without-building ]; then
    export TEST_RUNNER_CAN_LEAVE_APP=1
    # The first launch of the other app takes long
    xcrun simctl bootstatus "$DEVICE" -b
    xcrun simctl launch "$DEVICE" com.apple.Preferences
    # A simulator which was just started is busy for some minutes, which would disturb the playback
    for _ in $(seq 60); do
        LOAD=$(sysctl -n vm.loadavg | awk '{ print int($2) }')
        echo "$(date +%T) load $LOAD"
        [ "$LOAD" -ge 8 ] || break
        sleep 15
    done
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

# The log isn't always complete, so count the tests in the results
if [ "$ACTION" = test-without-building ]; then
    xcrun xcresulttool get test-results summary --path "build/$NAME.xcresult" > "build/$NAME-summary.json"
    python3 - "build/$NAME-summary.json" <<'END'
import json, sys
summary = json.load(open(sys.argv[1]))
counts = {key: summary.get(key, 0) for key in ("totalTestCount", "passedTests", "failedTests", "skippedTests")}
print("Results:", summary.get("result"), counts)
if summary.get("result") != "Passed" or counts["passedTests"] == 0 or counts["failedTests"]:
    sys.exit("error: not all tests passed")
END
fi
