/*****************************************************************************
 * OneDriveDownloadTickTests.m
 * VLC for iOS
 *****************************************************************************
 * Copyright (c) 2026 VideoLAN. All rights reserved.
 *
 * Refer to the COPYING file of the official project for license.
 *****************************************************************************/

#import <XCTest/XCTest.h>
#import <VLCKit/VLCKit.h>
#import "VLCOneDriveController.h"
#import "VLCOneDriveTableViewController.h"
#import "VLCCloudStorageTableViewCell.h"

@interface FakeOneDriveItem : NSObject
@property (nonatomic) BOOL isFolder;
@property (nonatomic) NSString *name;
@end
@implementation FakeOneDriveItem
@end

@interface FakeOneDriveScan : NSObject
@property (nonatomic) NSInteger numberOfDownloadedFiles;
@property (nonatomic) int64_t sizeOfDownloadedFiles;
@end
@implementation FakeOneDriveScan
@end

/// Stands in for VLCOneDriveController.
@interface FakeOneDriveController : NSObject
@property (nonatomic) NSArray *currentListFiles;
@property (nonatomic) BOOL isDownloaded;
@property (nonatomic) NSMutableArray<NSString *> *calls;
@property (nonatomic, weak) id delegate;
@end
@implementation FakeOneDriveController
- (BOOL)isItemDownloaded:(id)item { return self.isDownloaded; }
- (BOOL)removeDownloadOfItem:(FakeOneDriveItem *)item error:(NSError **)error { [self.calls addObject:@"remove file"]; return YES; }
- (BOOL)removeDownloadsOfScan:(id)scan error:(NSError **)error { [self.calls addObject:@"remove folder"]; return YES; }
- (void)startDownloadingODItem:(id)item { [self.calls addObject:@"download"]; }
- (BOOL)isAuthorized { return YES; }
- (BOOL)canPlayAll { return NO; }
- (BOOL)supportSorting { return NO; }
@end

@interface VLCOneDriveTableViewController (Tests)
- (void)triggerDownloadForCell:(VLCCloudStorageTableViewCell *)cell;
- (void)confirmRemovalOfFolder:(id)folder scan:(id)scan;
@end

@interface TestOneDriveTableViewController : VLCOneDriveTableViewController
@property (nonatomic) UIAlertController *alert;
@end
@implementation TestOneDriveTableViewController
- (void)presentViewController:(UIViewController *)viewController animated:(BOOL)animated completion:(void (^)(void))completion
{
    self.alert = (UIAlertController *)viewController;
}
@end

@interface OneDriveDownloadTickTests : XCTestCase
@end

@implementation OneDriveDownloadTickTests
{
    FakeOneDriveController *_controller;
    FakeOneDriveItem *_item;
    TestOneDriveTableViewController *_viewController;
    VLCCloudStorageTableViewCell *_cell;
}

- (void)setUp
{
    [super setUp];
    _item = [[FakeOneDriveItem alloc] init];
    _item.name = @"Movie.mkv";
    _controller = [[FakeOneDriveController alloc] init];
    _controller.currentListFiles = @[_item];
    _controller.calls = [[NSMutableArray alloc] init];
    _viewController = [[TestOneDriveTableViewController alloc] init];
    [_viewController setValue:_controller forKey:@"oneDriveController"];
    _cell = [VLCCloudStorageTableViewCell cellWithReuseIdentifier:@"OneDriveCell"];
}

- (void)tap:(UIAlertActionStyle)style
{
    for (UIAlertAction *action in _viewController.alert.actions) {
        if (action.style == style) {
            void (^handler)(UIAlertAction *) = [action valueForKey:@"handler"];
            if (handler)
                handler(action);
            return;
        }
    }
    XCTFail(@"no such button");
}

- (void)testTickReplacesTheDownloadButton
{
    _cell.isDownloaded = NO;
    UIImage *download = [_cell.downloadButton imageForState:UIControlStateNormal];
    NSString *downloadLabel = _cell.downloadButton.accessibilityLabel;
    XCTAssertNotNil(download);

    _cell.isDownloaded = YES;
    UIImage *tick = [_cell.downloadButton imageForState:UIControlStateNormal];
    XCTAssertTrue(tick.isSymbolImage);
    XCTAssertNotEqualObjects(tick, download);
    XCTAssertNotEqualObjects(_cell.downloadButton.accessibilityLabel, downloadLabel);

    // Cells are reused
    _cell.isDownloaded = NO;
    XCTAssertEqualObjects([_cell.downloadButton imageForState:UIControlStateNormal], download);
    XCTAssertEqualObjects(_cell.downloadButton.accessibilityLabel, downloadLabel);
}

- (void)testTickAsksBeforeRemoving
{
    _controller.isDownloaded = _cell.isDownloaded = YES;
    [_viewController triggerDownloadForCell:_cell];
    XCTAssertTrue([_viewController.alert.message containsString:@"Movie.mkv"]);
    XCTAssertEqualObjects(_controller.calls, @[], @"nothing happens before the answer");
    [self tap:UIAlertActionStyleCancel];
    XCTAssertEqualObjects(_controller.calls, @[], @"cancel keeps the file");
    [self tap:UIAlertActionStyleDestructive];
    XCTAssertEqualObjects(_controller.calls, @[@"remove file"]);
}

- (void)testDownloadButtonStillDownloads
{
    _cell.isDownloaded = NO;
    [_viewController triggerDownloadForCell:_cell];
    [self tap:UIAlertActionStyleDefault];
    XCTAssertEqualObjects(_controller.calls, @[@"download"]);
}

- (void)testFolderTickAsksBeforeRemoving
{
    _item.isFolder = YES;
    _item.name = @"Season 1";
    FakeOneDriveScan *scan = [[FakeOneDriveScan alloc] init];
    scan.numberOfDownloadedFiles = 7;
    [_viewController confirmRemovalOfFolder:_item scan:scan];
    XCTAssertTrue([_viewController.alert.message containsString:@"Season 1"]);
    XCTAssertTrue([_viewController.alert.message containsString:@"7"]);
    [self tap:UIAlertActionStyleCancel];
    XCTAssertEqualObjects(_controller.calls, @[]);
    [self tap:UIAlertActionStyleDestructive];
    XCTAssertEqualObjects(_controller.calls, @[@"remove folder"]);
}

- (void)testButtonsDoNotCoverTheText
{
    NSString *text = @"A name which is much too long to fit next to the buttons, even on a wide iPhone in landscape, so it has to be shortened";
    NSArray<UILabel *> *labels = @[_cell.folderTitleLabel, _cell.titleLabel, _cell.subtitleLabel];
    for (UILabel *label in labels) {
        label.text = text;
        label.hidden = NO;
    }

    for (NSNumber *width in @[@320, @393, @440]) {
        for (NSNumber *isDownloaded in @[@NO, @YES]) {
            for (NSNumber *isFavourite in @[@NO, @YES, @NO]) {
                _cell.isDownloaded = isDownloaded.boolValue;
                _cell.isFavourite = isFavourite.boolValue;
                _cell.frame = CGRectMake(0., 0., width.doubleValue, [VLCCloudStorageTableViewCell heightOfCell]);
                [_cell setNeedsLayout];
                [_cell layoutIfNeeded];

                [_cell.downloadButton layoutIfNeeded];
                CGRect icon = [_cell.contentView convertRect:_cell.downloadButton.imageView.bounds fromView:_cell.downloadButton.imageView];
                XCTAssertGreaterThan(icon.size.width, 20.);
                CGFloat end = CGRectGetMinX(icon) - 5.;
                for (UILabel *label in labels) {
                    XCTAssertLessThanOrEqual(CGRectGetMaxX(label.frame), end, @"%@ pt wide", width);
                    XCTAssertGreaterThan(label.frame.size.width, 100., @"%@ pt wide", width);
                }
                // Little space around the icon, but enough to tap it
                XCTAssertLessThanOrEqual(CGRectGetMinX(icon) - CGRectGetMaxX(_cell.titleLabel.frame), 9.5, @"%@ pt wide", width);
                XCTAssertLessThanOrEqual(CGRectGetMaxX(_cell.contentView.bounds) - CGRectGetMaxX(icon), 12.5, @"%@ pt wide", width);
                XCTAssertGreaterThanOrEqual(CGRectGetMaxX(_cell.contentView.bounds) - CGRectGetMaxX(icon), 5., @"%@ pt wide", width);
                XCTAssertGreaterThanOrEqual(_cell.downloadButton.frame.size.width, 44.);
                // Only folders can be favourites
                if (_cell.isFavourite)
                    end = CGRectGetMinX(_cell.favouriteButton.frame);
                XCTAssertLessThanOrEqual(CGRectGetMaxX(_cell.folderTitleLabel.frame), end, @"%@ pt wide", width);
                XCTAssertGreaterThan(CGRectGetMaxX(_cell.folderTitleLabel.frame), end - 20., @"uses the available space");
            }
        }
    }
}

@end
