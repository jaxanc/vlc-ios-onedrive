/*****************************************************************************
 * PlaybackTests.m
 * VLC for iOS
 *****************************************************************************
 * Copyright (c) 2026 VideoLAN. All rights reserved.
 *
 * Refer to the COPYING file of the official project for license.
 *****************************************************************************/

#import <XCTest/XCTest.h>
#import <VLCKit/VLCKit.h>
#import "VLCPlaybackService.h"
#import "VLCConstants.h"

/// Plays local files with the player of the app. The videos last 20 seconds, with 25 frames per second.
@interface PlaybackTests : XCTestCase
@end

static const double FrameRate = 25.;

@implementation PlaybackTests
{
    VLCPlaybackService *_service;
    UIWindow *_window;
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
    [super tearDown];
}

#pragma mark - helpers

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

/// Compares the time of the player with a clock.
- (void)checkSteadyPlayback:(NSString *)name duration:(NSTimeInterval)duration
{
    VLCMediaStats startStats = self.player.media.statistics;
    CFTimeInterval start = CACurrentMediaTime(), lastClock = start;
    double startTime = self.time, lastTime = startTime;
    double largestJump = 0, longestStall = 0, stallStart = start;

    while (lastClock - start < duration) {
        [self wait:.05];
        CFTimeInterval clock = CACurrentMediaTime();
        double time = self.time;
        // How far the player moved away from the clock since the last look at it
        double jump = (time - lastTime) - (clock - lastClock);
        largestJump = MAX(largestJump, time < lastTime ? lastTime - time : jump);
        if (time > lastTime)
            stallStart = clock;
        longestStall = MAX(longestStall, clock - stallStart);
        lastClock = clock;
        lastTime = time;
    }

    VLCMediaStats stats = self.player.media.statistics;
    double elapsed = lastClock - start;
    double speed = (lastTime - startTime) / elapsed;
    double frameRate = (stats.displayedPictures - startStats.displayedPictures) / elapsed;
    NSLog(@"PLAYBACK %@: speed %.3f, largest jump %.3f s, longest stall %.3f s, %.1f fps, %llu late, %llu lost, %llu lost audio",
          name, speed, largestJump, longestStall, frameRate,
          stats.latePictures - startStats.latePictures,
          stats.lostPictures - startStats.lostPictures,
          stats.lostAudioBuffers - startStats.lostAudioBuffers);

    XCTAssertEqualWithAccuracy(speed, 1., .05, @"%@ plays at normal speed", name);
    XCTAssertLessThan(largestJump, .5, @"%@ doesn't jump", name);
    XCTAssertLessThan(longestStall, .75, @"%@ doesn't freeze", name);
    XCTAssertGreaterThan(frameRate, FrameRate * .8, @"%@ is smooth", name);
}

#pragma mark - tests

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

- (void)testPictureReturnsAfterBackground
{
    if (![self start:@"PlaybackH264.mp4"])
        return;
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    for (NSUInteger x = 0; x < 3; x++) {
        double time = self.time;
        [center postNotificationName:UIApplicationWillResignActiveNotification object:UIApplication.sharedApplication];
        [center postNotificationName:UIApplicationDidEnterBackgroundNotification object:UIApplication.sharedApplication];
        [self wait:1];
        [center postNotificationName:UIApplicationWillEnterForegroundNotification object:UIApplication.sharedApplication];
        [center postNotificationName:UIApplicationDidBecomeActiveNotification object:UIApplication.sharedApplication];
        [self wait:.5];
        if (!self.player.isPlaying)
            [_service play];
        XCTAssertTrue([self waitForNewPictures], @"picture after coming back");
        XCTAssertNotNil(_service.videoOutputView.window, @"video is on the screen");
        XCTAssertGreaterThan(self.time, time - .5, @"doesn't start again");
    }
    [self wait:1];
    [self checkSteadyPlayback:@"after background" duration:4];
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

- (void)testPlaysToTheEnd
{
    if (![self start:@"PlaybackH264.mp4"])
        return;
    XCTestExpectation *end = [self expectationForNotification:VLCPlaybackServicePlaybackDidStop object:_service handler:nil];
    _service.playbackPosition = .85;
    [self waitForExpectations:@[end] timeout:15];
}

@end
