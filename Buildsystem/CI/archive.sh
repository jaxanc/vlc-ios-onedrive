#!/bin/bash
# Archives VLC-iOS-no-watch for the iPhone without needing a certificate or a registered device.
# Usage: archive.sh <team id> <build number>
#
# The archive is only signed ad hoc, to carry the entitlements. Exporting it replaces the signature.
set -euo pipefail

TEAM="$1"
BUILD_NUMBER="$2"
ARCHIVE=build/VLC.xcarchive
PREFIX=$(sed -n 's/^BUNDLE_IDENTIFIER_PREFIX=//p' Buildsystem/SharedConfig.xcconfig)
mkdir -p build

xcodebuild archive -workspace VLC.xcworkspace -scheme VLC-iOS-no-watch \
    -configuration Release -destination 'generic/platform=iOS' \
    -archivePath "$ARCHIVE" \
    -clonedSourcePackagesDirPath SourcePackages -onlyUsePackageVersionsFromResolvedFile \
    CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
    CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO > build/archive.log 2>&1

expand() {
    sed -e "s/\$(AppIdentifierPrefix)\$(KEYCHAIN_ACCESS_GROUP)/$TEAM.$PREFIX.vlc-ios/" \
        -e "s/\$(AppIdentifierPrefix)/$TEAM./" \
        -e "s/\$(GROUP_IDENTIFIER)/group.$PREFIX.vlc-ios/" "$1" > "$2"
    /usr/libexec/PlistBuddy -c "Add :application-identifier string $TEAM.$3" "$2"
    /usr/libexec/PlistBuddy -c "Add :com.apple.developer.team-identifier string $TEAM" "$2"
    plutil -lint "$2"
    if grep -F '$(' "$2"; then
        echo "error: unexpanded variable in $1"
        exit 1
    fi
}

APP=$(echo "$ARCHIVE"/Products/Applications/*.app)
# The App Store requires the iOS 27 SDK from April 2027
SDK=$(/usr/libexec/PlistBuddy -c "Print :DTSDKName" "$APP/Info.plist")
echo "SDK: $SDK"
if [ "$(echo "$SDK" | sed -nE 's/^iphoneos([0-9]+).*/\1/p')" -lt 27 ]; then
    echo "error: built with $SDK instead of the iOS 27 SDK"
    exit 1
fi
expand VLC-iOS-no-watchDebug.entitlements build/app.entitlements "$PREFIX.vlc-ios"
expand Sources/ShareExtension/VLCShareExtension.entitlements build/share.entitlements "$PREFIX.vlc-ios.shareextension"

find "$APP" -name '*.framework' -prune -print0 | xargs -0 -n1 codesign --force --sign -
find "$APP" -name '*.dylib' -print0 | xargs -0 -n1 codesign --force --sign -
codesign --force --sign - --entitlements build/share.entitlements "$APP"/PlugIns/VLC-ShareExtension.appex
codesign --force --sign - --entitlements build/app.entitlements "$APP"
codesign --verify --deep --strict "$APP"

find "$APP" -name '*.appex'
du -sh "$APP"
plutil -p "$APP/Info.plist" | grep -E '"CFBundle(Identifier|Version|ShortVersionString)"'
codesign -d --entitlements - --xml "$APP" 2>/dev/null | plutil -p -
