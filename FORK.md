# VLC with recursive OneDrive folder downloads

A personal fork of [VLC for iOS](https://code.videolan.org/videolan/vlc-ios). Changes:

- Downloading a OneDrive folder includes its subfolders and recreates them on the device
- Only media and subtitles are downloaded; files already on the device are skipped
- The number of files, their size and any lack of space are shown before downloading
- OneDrive uses Microsoft Graph instead of the archived OneDrive SDK, and logs in with the system's
  web browser. It only asks for read access to your files
- OneDrive downloads continue in the background, survive a restart of the app and show up in Transfers,
  where they can be cancelled
- Downloaded files, and folders with nothing left to download, show a tick. Tapping it offers to remove
  them from the device
- Downloaded files opened from the OneDrive list are played from the device instead of being streamed
- Failed downloads are reported, and the screen stays on while downloading
- The Debug and Release builds of `VLC-iOS-no-watch` drop CarPlay, Siri, iCloud, Apple Pay and multicast,
  which need a paid Apple developer account or Apple's approval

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

## Tests

Every feature comes with tests:

- `Buildsystem/Testing/OneDrive`: login, listing, downloads, folder scan, ticks and removing files. They
  run without an app or a simulator, see the command in `main.swift`
- `Buildsystem/Testing/Unit`: playback of the videos in `Videos` and the OneDrive screen, in the app on a
  simulated iPhone. Run them with `Buildsystem/CI/test.sh build-for-testing` and then
  `Buildsystem/CI/test.sh test-without-building`, or with the `VLC-iOS-Tests` scheme

The simulator doesn't use the video decoder of an iPhone, so problems with it only show up on a device.

## GitHub Actions

`Build` runs all the tests and builds the app on every push. `TestFlight` is started by hand and
uploads the app; the secrets it needs are listed in `.github/workflows/testflight.yml`.
The app is built with Xcode 27.2 and the iOS 27 SDK, which GitHub only offers on Apple silicon Macs.
The tests run on iOS 26 and iOS 27.
