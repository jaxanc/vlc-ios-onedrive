/*****************************************************************************
 * PlaybackTests.m
 * VLC for iOS
 *****************************************************************************
 * Copyright (c) 2026 VideoLAN. All rights reserved.
 *
 * Refer to the COPYING file of the official project for license.
 *****************************************************************************/

#import <XCTest/XCTest.h>
#import <AVFoundation/AVFoundation.h>
#import <VLCKit/VLCKit.h>
#import "VLCPlaybackService.h"
#import "VLCConstants.h"

/// Plays local files with the player of the app. The videos last 20 seconds, with 25 frames per second.
@interface PlaybackTests : XCTestCase
@end

@interface VLCPlaybackService (PlaybackTests)
- (void)mediaPlayerStateChanged:(VLCMediaPlayerState)currentState;
@end

static const double FrameRate = 25.;

@implementation PlaybackTests
{
    VLCPlaybackService *_service;
    UIWindow *_window;
    NSArray *_observers;
}

+ (void)setUp
{
    [super setUp];
    // The app launches without its delegate for unit tests, which provides the default settings
    [NSClassFromString(@"VLCAppDelegate") self];
}

- (void)setUp
{
    [super setUp];
    self.continueAfterFailure = YES;
    _service = [VLCPlaybackService sharedInstance];
    XCTAssertNotNil([[NSUserDefaults standardUserDefaults] objectForKey:kVLCSettingNetworkCaching], @"default settings");

    _observers = [self logEvents];
    // The videos are short, and would soon end if they went on where the last test closed them
    [self setContinuesPlayback:NO];

    // Stands in for the player's view controller
    [self waitUpTo:5 until:^BOOL { return self.windowScene != nil; }];
    XCTAssertNotNil(self.windowScene);
    _window = [[UIWindow alloc] initWithWindowScene:self.windowScene];
    _window.rootViewController = [[UIViewController alloc] init];
    [_window makeKeyAndVisible];
}

- (void)tearDown
{
    [self stop];
    _service.videoOutputView = nil;
    [self wait:.1];
    _window.hidden = YES;
    _window = nil;
    _service.repeatMode = VLCDoNotRepeat;
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:kVLCSettingContinuePlayback];
    for (id observer in _observers)
        [[NSNotificationCenter defaultCenter] removeObserver:observer];
    [super tearDown];
}

#pragma mark - helpers

- (void)setContinuesPlayback:(BOOL)continuesPlayback
{
    // Always or never, instead of asking
    [[NSUserDefaults standardUserDefaults] setInteger:continuesPlayback ? 1 : 2 forKey:kVLCSettingContinuePlayback];
}

- (UIWindowScene *)windowScene
{
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]])
            return (UIWindowScene *)scene;
    }
    return nil;
}

- (VLCMediaPlayer *)player
{
    return [_service valueForKey:@"mediaPlayer"];
}

- (double)time
{
    return self.player.time.value.doubleValue / 1000.;
}

- (uint64_t)displayedPictures
{
    return self.player.media.statistics.displayedPictures;
}

- (void)wait:(NSTimeInterval)duration
{
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:duration]];
}

- (BOOL)waitUpTo:(NSTimeInterval)timeout until:(BOOL (^)(void))condition
{
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while (!condition()) {
        if (end.timeIntervalSinceNow < 0)
            return NO;
        [self wait:.05];
    }
    return YES;
}

- (VLCMedia *)media:(NSString *)name
{
    NSURL *url = [[NSBundle bundleForClass:self.class] URLForResource:name.stringByDeletingPathExtension
                                                        withExtension:name.pathExtension];
    XCTAssertNotNil(url, @"%@", name);
    return [VLCMedia mediaWithURL:url];
}

- (void)play:(NSArray<NSString *> *)names
{
    NSMutableArray<VLCMedia *> *media = [[NSMutableArray alloc] init];
    for (NSString *name in names)
        [media addObject:[self media:name]];
    [_service playMediaList:[[VLCMediaList alloc] initWithArray:media] firstIndex:0 subtitlesFilePath:nil];
    _service.videoOutputView = _window.rootViewController.view;
}

- (void)stop
{
    [_service stopPlayback];
    XCTAssertTrue([self waitUpTo:10 until:^BOOL { return !self->_service.playerIsSetup && !self.player.isPlaying; }], @"playback stops");
}

/// Waits for pictures which weren't shown yet, in a view which is on the screen.
- (BOOL)waitForNewPictures
{
    uint64_t displayedPictures = self.displayedPictures;
    return [self waitUpTo:10 until:^BOOL {
        // The number starts again with every file
        return self.player.isPlaying && self.player.hasVideoOut
            && self.displayedPictures >= (self.displayedPictures < displayedPictures ? 5 : displayedPictures + 5);
    }];
}

/// Returns NO if the test can't go on.
- (BOOL)start:(NSString *)name
{
    NSDate *start = [NSDate date];
    [self play:@[name]];
    BOOL hasPicture = [self waitForNewPictures];
    VLCMediaStats stats = self.player.media.statistics;
    NSLog(@"PLAYBACK %@: %@ after %.2f s, state %@, %llu decoded, %llu displayed, video output %d", name,
          hasPicture ? @"picture" : @"NO PICTURE", -start.timeIntervalSinceNow, VLCMediaPlayerStateToString(self.player.state),
          stats.decodedVideo, stats.displayedPictures, self.player.hasVideoOut);
    XCTAssertTrue(hasPicture, @"%@ shows a picture", name);
    return hasPicture;
}

/// The machines which run the tests are sometimes too slow for a while, so this looks up to three times.
/// Not if the video stands still, as that has nothing to do with their speed.
- (void)checkSteadyPlayback:(NSString *)name duration:(NSTimeInterval)duration
{
    for (NSUInteger attempt = 1; attempt <= 3; attempt++) {
        NSString *problem;
        BOOL standsStill = NO;
        if ([self playsSteadily:name duration:duration problem:&problem standsStill:&standsStill])
            return;
        [self logState:problem];
        if (standsStill || attempt == 3) {
            XCTFail(@"%@ %@", name, problem);
            return;
        }
        _service.playbackPosition = .1;
        [self wait:1.5];
    }
}

/// Compares the time of the player with a clock.
- (BOOL)playsSteadily:(NSString *)name duration:(NSTimeInterval)duration problem:(NSString **)problem standsStill:(BOOL *)standsStill
{
    // The player only updates its time about once per second, so compare them right after an update
    double lastTime = self.time;
    [self waitForTimeAfter:&lastTime];
    double startTime = lastTime;
    CFTimeInterval start = CACurrentMediaTime(), lastUpdate = start, lastPicture = start;
    VLCMediaStats startStats = self.player.media.statistics;
    uint64_t displayedPictures = startStats.displayedPictures;
    double largestDeviation = 0, longestStall = 0, longestTimeWithoutPicture = 0;

    while (CACurrentMediaTime() - start < duration) {
        [self wait:.01];
        CFTimeInterval clock = CACurrentMediaTime();
        double time = self.time;
        if (time != lastTime) {
            largestDeviation = MAX(largestDeviation, fabs((time - startTime) - (clock - start)));
            lastTime = time;
            lastUpdate = clock;
        }
        if (self.displayedPictures != displayedPictures) {
            displayedPictures = self.displayedPictures;
            lastPicture = clock;
        }
        longestStall = MAX(longestStall, clock - lastUpdate);
        longestTimeWithoutPicture = MAX(longestTimeWithoutPicture, clock - lastPicture);
    }

    VLCMediaStats stats = self.player.media.statistics;
    double frameRate = (stats.displayedPictures - startStats.displayedPictures) / (CACurrentMediaTime() - start);
    NSLog(@"PLAYBACK %@: at most %.3f s off, %.3f s without time update, %.3f s without picture, %.1f fps, %llu late, %llu lost, %llu lost audio",
          name, largestDeviation, longestStall, longestTimeWithoutPicture, frameRate,
          stats.latePictures - startStats.latePictures,
          stats.lostPictures - startStats.lostPictures,
          stats.lostAudioBuffers - startStats.lostAudioBuffers);

    if (!self.player.isPlaying || frameRate < 1.) {
        *standsStill = YES;
        *problem = @"stands still";
    } else if (largestDeviation >= .3) {
        *problem = @"doesn't play at normal speed, or jumps";
    } else if (longestStall >= 1.6 || longestTimeWithoutPicture >= 1.) {
        *problem = @"freezes";
    } else if (frameRate <= FrameRate * .8) {
        *problem = @"isn't smooth";
    } else {
        return YES;
    }
    return NO;
}

- (void)waitForTimeAfter:(double *)time
{
    double previous = *time;
    [self waitUpTo:3 until:^BOOL { return self.time != previous; }];
    *time = self.time;
}

#pragma mark - tests

/// The first video after a launch has to load fonts and decoders, which takes long on a simulator.
/// Runs before the other tests, which are sorted by name, and only reports how well it went.
- (void)test0FirstVideoAfterLaunch
{
    if (![self start:@"PlaybackH264.mkv"])
        return;
    XCTExpectedFailureOptions *options = [XCTExpectedFailureOptions nonStrictOptions];
    XCTExpectFailureWithOptionsInBlock(@"Slow start of the simulator", options, ^{
        [self checkSteadyPlayback:@"first video" duration:6];
    });
}

- (void)testH264InMP4PlaysSteadily
{
    if (![self start:@"PlaybackH264.mp4"])
        return;
    [self checkSteadyPlayback:@"PlaybackH264.mp4" duration:10];
}

- (void)testH264InMKVPlaysSteadily
{
    if (![self start:@"PlaybackH264.mkv"])
        return;
    [self checkSteadyPlayback:@"PlaybackH264.mkv" duration:10];
}

- (void)testHEVCInMKVPlaysSteadily
{
    if (![self start:@"PlaybackHEVC.mkv"])
        return;
    [self checkSteadyPlayback:@"PlaybackHEVC.mkv" duration:10];
}

- (void)testPictureShowsOnEveryStart
{
    NSArray *names = @[@"PlaybackH264.mp4", @"PlaybackHEVC.mkv", @"PlaybackH264.mkv"];
    for (NSUInteger x = 0; x < 12; x++) {
        if (![self start:names[x % names.count]])
            return;
        [self stop];
    }
}

- (void)testPictureShowsWhenSwitchingWithoutStopping
{
    for (NSString *name in @[@"PlaybackH264.mp4", @"PlaybackHEVC.mkv", @"PlaybackH264.mkv", @"PlaybackH264.mp4"])
        if (![self start:name])
            return;
    [self checkSteadyPlayback:@"after switching" duration:4];
}

/// The player stops asynchronously, and must not take the next video along.
- (void)testReopeningRightAfterClosing
{
    NSArray *names = @[@"PlaybackH264.mp4", @"PlaybackHEVC.mkv", @"PlaybackH264.mkv"];
    for (NSUInteger x = 0; x < 15; x++) {
        if (![self start:names[x % names.count]])
            return;
        [_service stopPlayback];
        // From the same moment up to about the time it takes to stop
        if (x % 5 > 0)
            [self wait:.05 * (x % 5)];
    }
}

- (void)testLateStopOfThePreviousVideo
{
    [self play:@[@"PlaybackH264.mp4"]];
    // Reported before the player got to open the video
    [_service mediaPlayerStateChanged:VLCMediaPlayerStateStopped];
    XCTAssertTrue([self waitForNewPictures], @"the new video goes on");
    XCTAssertTrue(_service.playerIsSetup);

    XCTestExpectation *end = [self expectationForNotification:VLCPlaybackServicePlaybackDidStop object:_service handler:nil];
    [_service mediaPlayerStateChanged:VLCMediaPlayerStateStopped];
    [self waitForExpectations:@[end] timeout:5];
}

- (void)testSeeking
{
    if (![self start:@"PlaybackH264.mkv"])
        return;
    for (NSNumber *position in @[@.5, @.1, @.7, @.3]) {
        double target = position.doubleValue * 20.;
        _service.playbackPosition = position.floatValue;
        XCTAssertTrue([self waitUpTo:5 until:^BOOL { return fabs(self.time - target) < 2.; }],
                      @"seeks to %.0f s instead of %.1f s", target, self.time);
        XCTAssertTrue([self waitForNewPictures], @"picture after seeking to %.0f s", target);
    }
    [self wait:1];
    [self checkSteadyPlayback:@"after seeking" duration:4];
}

- (void)testPauseAndResume
{
    if (![self start:@"PlaybackH264.mp4"])
        return;
    [self wait:1];
    for (NSUInteger x = 0; x < 3; x++) {
        [_service pause];
        XCTAssertTrue([self waitUpTo:3 until:^BOOL { return !self.player.isPlaying; }], @"pauses");
        [self wait:.3];
        double time = self.time;
        [self wait:1];
        XCTAssertEqualWithAccuracy(self.time, time, .1, @"stays at the same time while paused");
        [_service play];
        XCTAssertTrue([self waitForNewPictures], @"picture after the pause");
        XCTAssertLessThan(fabs(self.time - time), 3., @"goes on where it was paused");
    }
    [self wait:1];
    [self checkSteadyPlayback:@"after pausing" duration:4];
}

- (void)logState:(NSString *)name
{
    NSLog(@"PLAYBACK %@: state %@, playing %d, set up %d, time %.2f, displayed %llu, application state %ld", name,
          VLCMediaPlayerStateToString(self.player.state), self.player.isPlaying, _service.playerIsSetup, self.time,
          self.displayedPictures, (long)UIApplication.sharedApplication.applicationState);
}

/// Logs what changes the state of the player, until the returned observers are removed.
- (NSArray *)logEvents
{
    NSMutableArray *observers = [[NSMutableArray alloc] init];
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    for (NSString *name in @[VLCMediaPlayerStateChangedNotification, VLCPlaybackServicePlaybackDidStart,
                             VLCPlaybackServicePlaybackDidPause, VLCPlaybackServicePlaybackDidResume,
                             VLCPlaybackServicePlaybackDidStop, AVAudioSessionInterruptionNotification,
                             UIApplicationDidEnterBackgroundNotification, UIApplicationDidBecomeActiveNotification]) {
        [observers addObject:[center addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *notification) {
            NSLog(@"PLAYBACK event %@, state %@ %@", name, VLCMediaPlayerStateToString(self.player.state), (id)notification.userInfo ?: @"");
        }]];
    }
    return observers;
}

/// Leaves the app and comes back by means of the script which runs the tests.
- (BOOL)leaveAppFor:(NSTimeInterval)duration
{
    XCTestExpectation *background = [self expectationForNotification:UIApplicationDidEnterBackgroundNotification object:nil handler:nil];
    XCTestExpectation *active = [self expectationForNotification:UIApplicationDidBecomeActiveNotification object:nil handler:nil];
    NSString *request = [NSString stringWithFormat:@"%@ %.0f\n", NSBundle.mainBundle.bundleIdentifier, duration];
    XCTAssertTrue([request writeToFile:@"/tmp/vlc-leave-app" atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    return [XCTWaiter waitForExpectations:@[background, active] timeout:duration + 180 enforceOrder:YES] == XCTWaiterResultCompleted;
}

- (void)testPictureReturnsAfterLeavingTheApp
{
    if (!NSProcessInfo.processInfo.environment[@"CAN_LEAVE_APP"])
        XCTSkip(@"Needs Buildsystem/CI/test.sh");
    if (![self start:@"PlaybackH264.mp4"])
        return;
    // Switching the app can take longer than the video
    _service.repeatMode = VLCRepeatCurrentItem;
    XCTAssertTrue([self leaveAppFor:3], @"leaves the app and comes back");
    [self logState:@"back in the app"];
    XCTAssertTrue([self waitForNewPictures], @"picture after coming back");
    XCTAssertNotNil(_service.videoOutputView.window, @"video is on the screen");
    _service.playbackPosition = .1;
    [self wait:1.5];
    [self checkSteadyPlayback:@"after leaving the app" duration:4];
}

- (void)testPausedPictureReturnsAfterLeavingTheApp
{
    if (!NSProcessInfo.processInfo.environment[@"CAN_LEAVE_APP"])
        XCTSkip(@"Needs Buildsystem/CI/test.sh");
    if (![self start:@"PlaybackH264.mp4"])
        return;
    [self wait:1];
    [_service pause];
    [self wait:.5];
    double time = self.time;
    XCTAssertTrue([self leaveAppFor:3], @"leaves the app and comes back");
    [self logState:@"back in the app"];
    XCTAssertFalse(self.player.isPlaying, @"is still paused");
    [_service play];
    XCTAssertTrue([self waitForNewPictures], @"picture after going on");
    XCTAssertLessThan(fabs(self.time - time), 3., @"goes on where it was paused");
    [self wait:1];
    [self checkSteadyPlayback:@"paused while away" duration:4];
}

- (void)testBackgroundNotifications
{
    if ([self start:@"PlaybackH264.mp4"]) {
        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
        for (NSUInteger x = 0; x < 3; x++) {
            [center postNotificationName:UIApplicationWillResignActiveNotification object:UIApplication.sharedApplication];
            [center postNotificationName:UIApplicationDidEnterBackgroundNotification object:UIApplication.sharedApplication];
            [self wait:1];
            [self logState:@"in the background"];
            [center postNotificationName:UIApplicationWillEnterForegroundNotification object:UIApplication.sharedApplication];
            [center postNotificationName:UIApplicationDidBecomeActiveNotification object:UIApplication.sharedApplication];
            [self wait:.5];
            [self logState:@"in the foreground"];
            XCTAssertTrue([self waitForNewPictures], @"picture after coming back");
        }
        [self wait:1];
        [self logState:@"before the check"];
        [self checkSteadyPlayback:@"after background" duration:4];
        [self logState:@"after the check"];
    }
}

- (void)testNextFileShowsPicture
{
    [self play:@[@"PlaybackH264.mp4", @"PlaybackHEVC.mkv"]];
    BOOL hasPicture = [self waitForNewPictures];
    XCTAssertTrue(hasPicture, @"picture of the first file");
    if (!hasPicture)
        return;
    VLCMedia *first = self.player.media;
    _service.playbackPosition = .9;
    XCTAssertTrue([self waitUpTo:10 until:^BOOL { return self.player.media != nil && ![self.player.media.url isEqual:first.url]; }], @"next file starts");
    XCTAssertTrue([self waitForNewPictures], @"picture of the next file");
    [self wait:1];
    [self checkSteadyPlayback:@"next file" duration:4];
}

- (void)testContinuesWhereTheVideoWasClosed
{
    if (![self start:@"PlaybackH264.mp4"])
        return;
    XCTAssertLessThan(self.time, 5., @"starts at the beginning if it shouldn't continue");
    _service.playbackPosition = .5;
    [self wait:2.5];
    [self stop];

    [self setContinuesPlayback:YES];
    if (![self start:@"PlaybackH264.mp4"])
        return;
    XCTAssertTrue([self waitUpTo:3 until:^BOOL { return self.time > 8.; }], @"continues at %.1f s", self.time);
    [self wait:1];
    [self checkSteadyPlayback:@"continued" duration:4];
}

- (void)testPlaysToTheEnd
{
    if (![self start:@"PlaybackH264.mp4"])
        return;
    XCTestExpectation *end = [self expectationForNotification:VLCPlaybackServicePlaybackDidStop object:_service handler:nil];
    _service.playbackPosition = .85;
    [self waitForExpectations:@[end] timeout:15];
}

@end
