# VLC with recursive OneDrive folder downloads

A personal fork of [VLC for iOS](https://code.videolan.org/videolan/vlc-ios). Changes:

- Downloading a OneDrive folder includes its subfolders and recreates them on the device
- Only media and subtitles are downloaded; files already on the device are skipped
- The number of files, their size and any lack of space are shown before downloading
- Failed downloads are reported, and the screen stays on while downloading
- The Debug and Release builds of `VLC-iOS-no-watch` drop CarPlay, Siri, iCloud, Apple Pay and multicast,
  which need a paid Apple developer account or Apple's approval

Not included: downloads are suspended while VLC is in the background.

## Building

1. `sudo gem install cocoapods`, then `pod install` in this folder.
2. In `Buildsystem/SharedConfig.xcconfig`, change `com.jaxanc` if you aren't the owner of this fork.
3. In `Sources/Cloud/Services/OneDrive/VLCOneDriveConstants.h`, set `kVLCOneDriveClientID` (see below).
4. Open `VLC.xcworkspace`, select the `VLC-iOS-no-watch` scheme and your iPhone.
5. Under Signing & Capabilities, select your team for `VLC-iOS-no-watch` and `VLC-ShareExtension`.
6. Run.

## OneDrive client ID

1. In the [Microsoft Entra admin center](https://entra.microsoft.com), open App registrations > New
   registration. A directory is required, which signing up for Azure creates.
2. Select "Personal Microsoft accounts" as the supported account type.
3. Under Authentication, add the "Mobile and desktop applications" platform with the redirect URI
   `https://login.live.com/oauth20_desktop.srf`, and allow public client flows.
4. Copy the Application (client) ID.

The client ID is not a secret. No client secret is needed.
