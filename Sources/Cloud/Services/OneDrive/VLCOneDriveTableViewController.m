/*****************************************************************************
 * VLCOneDriveTableViewController.m
 * VLC for iOS
 *****************************************************************************
 * Copyright (c) 2014-2019 VideoLAN. All rights reserved.
 * $Id$
 *
 * Authors: Felix Paul Kühne <fkuehne # videolan.org>
 *          Pierre Sagaspe <pierre.sagaspe # me.com>
 *
 * Refer to the COPYING file of the official project for license.
 *****************************************************************************/

#import "VLCOneDriveTableViewController.h"
#import "VLCOneDriveController.h"
#import "VLCCloudStorageTableViewCell.h"
#import "VLCPlaybackService.h"
#import "VLCProgressView.h"
#import "NSString+SupportedMedia.h"
#import "VLC-Swift.h"

@interface VLCOneDriveTableViewController () <VLCCloudStorageDelegate>
{
    VLCOneDriveController *_oneDriveController;
}
@end

@implementation VLCOneDriveTableViewController

- (void)viewDidLoad {
    [super viewDidLoad];

    [self prepareOneDriveControllerIfNeeded];
    self.controller = _oneDriveController;
    self.controller.delegate = self;

    self.navigationItem.titleView = [[UIImageView alloc] initWithImage:[UIImage imageNamed:@"OneDriveWhite"]];
    self.navigationItem.titleView.contentMode = UIViewContentModeScaleAspectFit;

    [self.cloudStorageLogo setImage:[UIImage imageNamed:@"OneDriveWhite"]];

    [self.cloudStorageLogo sizeToFit];
    self.cloudStorageLogo.center = self.view.center;

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(updateDownloadedItems)
                                                 name:VLCOneDriveControllerDownloadedItemsUpdated
                                               object:_oneDriveController];
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    [self updateViewAfterSessionChange];
    self.authorizationInProgress = NO;
    [self prepareOneDriveControllerIfNeeded];
    // Files might have been deleted in the media library
    [self updateDownloadedItems];
    [_oneDriveController checkDownloadedFolders];
}

- (void)updateDownloadedItems
{
    for (VLCCloudStorageTableViewCell *cell in self.tableView.visibleCells) {
        cell.isDownloaded = [_oneDriveController isItemDownloaded:cell.oneDriveFile];
    }
}

- (void)prepareOneDriveControllerIfNeeded
{
    if (!_oneDriveController) {
        _oneDriveController = [VLCOneDriveController sharedInstance];
        _oneDriveController.presentingViewController = self;
    }
}

#pragma mark - generic interface interaction

- (void)goBack
{
    if ([_oneDriveController leaveFolder]) {
        self.title = _oneDriveController.currentFolder.name;
        [self.activityIndicator startAnimating];
    } else {
        // We're at root, we need to pop the view
        [self.navigationController popViewControllerAnimated:YES];
    }
}

#pragma mark - table view data source

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    static NSString *CellIdentifier = @"OneDriveCell";

    VLCCloudStorageTableViewCell *cell = (VLCCloudStorageTableViewCell *)[tableView dequeueReusableCellWithIdentifier:CellIdentifier];
    if (cell == nil)
        cell = [VLCCloudStorageTableViewCell cellWithReuseIdentifier:CellIdentifier];

    NSArray *items = _oneDriveController.currentListFiles;

    if (indexPath.row < items.count) {
        cell.oneDriveFile = items[indexPath.row];
        cell.isDownloaded = [_oneDriveController isItemDownloaded:cell.oneDriveFile];
        cell.delegate = self;
    }

    return cell;
}

#pragma mark - table view delegate

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    NSArray *items = _oneDriveController.currentListFiles;
    NSInteger row = indexPath.row;
    if (row >= items.count)
        return;

    VLCOneDriveItem *selectedItem = items[row];

    if (selectedItem.isFolder) {
        [self.activityIndicator startAnimating];
        [_oneDriveController openFolder:selectedItem];
        self.title = selectedItem.name;
    } else {
        NSURL *url = [_oneDriveController playbackURLOfItem:selectedItem];
        if (url) {
            VLCMediaList *mediaList;
            NSString *subtitlePath = nil;
            NSInteger positionIndex = 0;
            VLCMedia *mediaToPlay = [VLCMedia mediaWithURL:url];
            mediaToPlay = [_oneDriveController setMediaNameMetadata:mediaToPlay withName:selectedItem.name];
            VLCPlayNextItemMode playNextItemMode = [[NSUserDefaults standardUserDefaults] integerForKey:kVLCPlayNextItemMode];
            if (playNextItemMode == VLCPlayNextItemModePlaylistsOnly || playNextItemMode == VLCPlayNextItemModeNever) {
                mediaList = [[VLCMediaList alloc] initWithArray:@[mediaToPlay]];
                subtitlePath = [_oneDriveController configureSubtitleWithFileName:selectedItem.name
                                                                      folderItems:items];
            } else {
                mediaList = [self createMediaListWithODItem:selectedItem positionIndex:&positionIndex];
            }
            [self streamMediaList:mediaList startingAtIndex:positionIndex subtitlesFilePath:subtitlePath];
        } else {
            UIAlertController *alertController = [UIAlertController alertControllerWithTitle:NSLocalizedString(@"ERROR", nil)
                                                                                     message:NSLocalizedString(@"ONEDRIVE_MEDIA_WITHOUT_URL", nil)
                                                                              preferredStyle:UIAlertControllerStyleAlert];

            UIAlertAction *okAction = [UIAlertAction actionWithTitle:NSLocalizedString(@"BUTTON_OK", nil)
                                                               style:UIAlertActionStyleCancel
                                                             handler:nil];

            [alertController addAction:okAction];
            [self presentViewController:alertController animated:YES completion:nil];
        }
    }
    [self.tableView deselectRowAtIndexPath:indexPath animated:NO];
}

- (void)streamMediaList:(VLCMediaList *)mediaList startingAtIndex:(NSInteger)startIndex subtitlesFilePath:(NSString *)subtitlesFilePath
{
    if (mediaList.count <= 0) {
        NSLog(@"VLCOneDriveTableViewController: Empty or wrong mediaList");
        return;
    }

    VLCPlaybackService *vpc = [VLCPlaybackService sharedInstance];
    [vpc playMediaList:mediaList firstIndex:startIndex subtitlesFilePath:subtitlesFilePath];
}

- (VLCMediaList *)createMediaListWithODItem:(VLCOneDriveItem *)item positionIndex:(NSInteger *)index
{
    NSUInteger counter = 0;
    NSArray *folderItems = _oneDriveController.currentListFiles;
    VLCMediaList *mediaList = [[VLCMediaList alloc] init];
    for (VLCOneDriveItem *tmpItem in folderItems) {
        if (tmpItem.isFolder || [tmpItem.name isSupportedSubtitleFormat]) {
            continue;
        }
        NSURL *url = [_oneDriveController playbackURLOfItem:tmpItem];
        if (url) {
            VLCMedia *media = [_oneDriveController setMediaNameMetadata:[VLCMedia mediaWithURL:url]
                                                               withName:tmpItem.name];
            [mediaList addMedia:media];
            NSString *subtitlePath = [_oneDriveController configureSubtitleWithFileName:tmpItem.name
                                                                            folderItems:folderItems];
            if (subtitlePath) {
                [[mediaList mediaAtIndex:counter] addOptions:@{ kVLCSettingSubtitlesFilePath : subtitlePath }];
            }
            // Index needed to know where to begin in the medialist
            if (item == tmpItem) {
                *index = mediaList.count - 1;
            }

            counter++;
        }
    }
    return mediaList;
}

- (VLCMediaList *)createMediaList
{
    return [self createMediaListWithODItem:nil positionIndex:0];
}

- (void)playAllAction:(id)sender
{
    [self streamMediaList:[self createMediaList] startingAtIndex:0 subtitlesFilePath:nil];
}

#pragma mark - login dialog

- (void)loginAction:(id)sender
{
    if (![_oneDriveController isAuthorized]) {
        self.authorizationInProgress = YES;
        [_oneDriveController loginWithViewController:self];
    } else
        [_oneDriveController logout];
}

#pragma mark - onedrive controller delegation

- (void)sessionWasUpdated
{
    [self updateViewAfterSessionChange];
}

#pragma mark - cell delegation

- (void)triggerDownloadForCell:(VLCCloudStorageTableViewCell *)cell
{
    NSIndexPath *indexPath = [self.tableView indexPathForCell:cell];
    VLCOneDriveItem *selectedItem = _oneDriveController.currentListFiles[indexPath.row];

    if (selectedItem.isFolder) {
        [self scanFolder:selectedItem];
        return;
    }

    if (cell.isDownloaded) {
        [self confirmRemovalOfItem:selectedItem];
        return;
    }

    UIAlertController *alertController = [UIAlertController alertControllerWithTitle:NSLocalizedString(@"DROPBOX_DOWNLOAD", nil)
                                                                             message:[NSString stringWithFormat:NSLocalizedString(@"DROPBOX_DL_LONG", nil),
                                                                                      selectedItem.name,
                                                                                      [[UIDevice currentDevice] model]]
                                                                      preferredStyle:UIAlertControllerStyleAlert];

    UIAlertAction *downloadAction = [UIAlertAction actionWithTitle:NSLocalizedString(@"BUTTON_DOWNLOAD", nil)
                                                             style:UIAlertActionStyleDefault
                                                           handler:^(UIAlertAction *alertAction){
        [self->_oneDriveController startDownloadingODItem:selectedItem];
    }];
    UIAlertAction *cancelAction = [UIAlertAction actionWithTitle:NSLocalizedString(@"BUTTON_CANCEL", nil)
                                                           style:UIAlertActionStyleCancel
                                                         handler:nil];


    [alertController addAction:downloadAction];
    [alertController addAction:cancelAction];
    [self presentViewController:alertController animated:YES completion:nil];
}

- (void)confirmRemovalOfItem:(VLCOneDriveItem *)item
{
    NSString *message = [NSString stringWithFormat:NSLocalizedString(@"ONEDRIVE_REMOVE_DOWNLOAD_LONG", nil),
                         item.name, [[UIDevice currentDevice] model]];
    [self confirmRemovalWithMessage:message handler:^BOOL(NSError **error) {
        return [self->_oneDriveController removeDownloadOfItem:item error:error];
    }];
}

- (void)confirmRemovalOfFolder:(VLCOneDriveItem *)folder scan:(VLCOneDriveFolderScan *)scan
{
    NSString *message = [NSString stringWithFormat:NSLocalizedString(@"ONEDRIVE_REMOVE_FOLDER_LONG", nil),
                         folder.name,
                         [self stringForNumberOfFiles:scan.numberOfDownloadedFiles],
                         [self stringForSize:scan.sizeOfDownloadedFiles],
                         [[UIDevice currentDevice] model]];
    [self confirmRemovalWithMessage:message handler:^BOOL(NSError **error) {
        return [self->_oneDriveController removeDownloadsOfScan:scan error:error];
    }];
}

- (void)confirmRemovalWithMessage:(NSString *)message handler:(BOOL (^)(NSError **error))handler
{
    UIAlertController *alertController = [UIAlertController alertControllerWithTitle:NSLocalizedString(@"ONEDRIVE_REMOVE_DOWNLOAD", nil)
                                                                             message:message
                                                                      preferredStyle:UIAlertControllerStyleAlert];
    [alertController addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"BUTTON_REMOVE", nil)
                                                        style:UIAlertActionStyleDestructive
                                                      handler:^(UIAlertAction *action) {
        NSError *error;
        if (!handler(&error))
            [VLCAlertViewController alertViewManagerWithTitle:NSLocalizedString(@"ERROR", nil)
                                                 errorMessage:error.localizedDescription
                                               viewController:self];
    }]];
    [alertController addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"BUTTON_CANCEL", nil)
                                                        style:UIAlertActionStyleCancel
                                                      handler:nil]];
    [self presentViewController:alertController animated:YES completion:nil];
}

#pragma mark - folder download

- (void)scanFolder:(VLCOneDriveItem *)folder
{
    __block NSProgress *progress;
    NSString *message = [NSString stringWithFormat:NSLocalizedString(@"ONEDRIVE_FOLDER_SCANNING", nil), folder.name];
    NSString *title = [_oneDriveController isItemDownloaded:folder] ? NSLocalizedString(@"ONEDRIVE_REMOVE_DOWNLOAD", nil) : NSLocalizedString(@"ONEDRIVE_DOWNLOAD_FOLDER", nil);
    UIAlertController *scanAlert = [UIAlertController alertControllerWithTitle:title
                                                                       message:message
                                                                preferredStyle:UIAlertControllerStyleAlert];
    [scanAlert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"BUTTON_CANCEL", nil)
                                                  style:UIAlertActionStyleCancel
                                                handler:^(UIAlertAction *action) {
        [progress cancel];
    }]];

    [self presentViewController:scanAlert animated:YES completion:^{
        progress = [self->_oneDriveController scanFolder:folder
                                       completionHandler:^(VLCOneDriveFolderScan *scan, NSError *error) {
            // Dismissed by the cancel button just before the scan ended
            if (scanAlert.presentingViewController == nil || scanAlert.isBeingDismissed)
                return;

            [scanAlert dismissViewControllerAnimated:YES completion:^{
                if (error) {
                    [self showFolderAlertWithMessage:error.localizedDescription scan:nil];
                } else if ([self->_oneDriveController isItemDownloaded:folder] && scan.numberOfDownloadedFiles > 0) {
                    [self confirmRemovalOfFolder:folder scan:scan];
                } else {
                    [self confirmDownloadOfFolder:folder scan:scan];
                }
            }];
        }];
    }];
}

- (void)confirmDownloadOfFolder:(VLCOneDriveItem *)folder scan:(VLCOneDriveFolderScan *)scan
{
    NSMutableArray<NSString *> *lines = [[NSMutableArray alloc] init];

    if (scan.numberOfNewFiles == 0) {
        [lines addObject:[NSString stringWithFormat:NSLocalizedString(@"ONEDRIVE_FOLDER_NOTHING_TO_DOWNLOAD", nil), folder.name]];
    } else {
        [lines addObject:[NSString stringWithFormat:NSLocalizedString(@"ONEDRIVE_FOLDER_SUMMARY", nil),
                          folder.name,
                          [self stringForNumberOfFiles:scan.numberOfNewFiles],
                          [self stringForSize:scan.sizeOfNewFiles]]];
    }

    if (scan.numberOfExistingFiles > 0) {
        [lines addObject:[NSString stringWithFormat:NSLocalizedString(@"ONEDRIVE_FOLDER_ALREADY_DOWNLOADED", nil),
                          [self stringForNumberOfFiles:scan.numberOfExistingFiles]]];
    }

    int64_t availableCapacity = [_oneDriveController availableCapacity];
    if (scan.sizeOfNewFiles > availableCapacity) {
        [lines addObject:[NSString stringWithFormat:NSLocalizedString(@"ONEDRIVE_FOLDER_NOT_ENOUGH_SPACE", nil),
                          [self stringForSize:availableCapacity]]];
    }

    [self showFolderAlertWithMessage:[lines componentsJoinedByString:@"\n\n"]
                                scan:scan.numberOfNewFiles > 0 ? scan : nil];
}

/// Offers to download the files of the scan, if there is one.
- (void)showFolderAlertWithMessage:(NSString *)message scan:(VLCOneDriveFolderScan *)scan
{
    NSString *title = scan ? NSLocalizedString(@"ONEDRIVE_DOWNLOAD_FOLDER", nil) : NSLocalizedString(@"BUTTON_DOWNLOAD", nil);
    UIAlertController *alertController = [UIAlertController alertControllerWithTitle:title
                                                                             message:message
                                                                      preferredStyle:UIAlertControllerStyleAlert];
    if (scan) {
        [alertController addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"BUTTON_DOWNLOAD", nil)
                                                            style:UIAlertActionStyleDefault
                                                          handler:^(UIAlertAction *action) {
            [self->_oneDriveController downloadFilesOfScan:scan];
        }]];
    }
    [alertController addAction:[UIAlertAction actionWithTitle:scan ? NSLocalizedString(@"BUTTON_CANCEL", nil) : NSLocalizedString(@"BUTTON_OK", nil)
                                                        style:UIAlertActionStyleCancel
                                                      handler:nil]];
    [self presentViewController:alertController animated:YES completion:nil];
}

- (NSString *)stringForNumberOfFiles:(NSUInteger)count
{
    if (count == 1)
        return NSLocalizedString(@"ONE_FILE", nil);
    return [NSString stringWithFormat:NSLocalizedString(@"NUM_OF_FILES", nil), (int)count];
}

- (NSString *)stringForSize:(int64_t)size
{
    return [NSByteCountFormatter stringFromByteCount:size countStyle:NSByteCountFormatterCountStyleFile];
}

@end
