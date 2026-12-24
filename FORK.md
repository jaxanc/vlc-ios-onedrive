# VLC with recursive OneDrive folder downloads

A personal fork of [VLC for iOS](https://code.videolan.org/videolan/vlc-ios). Changes:

- Downloading a OneDrive folder includes its subfolders and recreates them on the device
- Only media and subtitles are downloaded; files already on the device are skipped
- The number of files, their size and any lack of space are shown before downloading
- OneDrive uses Microsoft Graph instead of the archived OneDrive SDK, and logs in with the system's
  web browser. It only asks for read access to your files
- OneDrive downloads continue in the background, survive a restart of the app and show up in Transfers,
  where they can be cancelled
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
3. Under Authentication, add the "iOS / macOS" platform with the bundle ID of the app,
   `com.jaxanc.vlc-ios`. The redirect URI has to be `msauth.com.jaxanc.vlc-ios://auth`.
4. Copy the Application (client) ID.

The client ID is not a secret. No client secret is needed.

## GitHub Actions

`Build` runs the OneDrive tests and builds the app on every push. `TestFlight` is started by hand and
uploads the app; the secrets it needs are listed in `.github/workflows/testflight.yml`.
