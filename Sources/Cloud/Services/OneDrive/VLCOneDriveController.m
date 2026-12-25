/*****************************************************************************
 * VLCOneDriveController.m
 * VLC for iOS
 *****************************************************************************
 * Copyright (c) 2014-2019 VideoLAN. All rights reserved.
 * $Id$
 *
 * Authors: Felix Paul Kühne <fkuehne # videolan.org>
 *
 * Refer to the COPYING file of the official project for license.
 *****************************************************************************/

#import "VLCOneDriveController.h"
#import "VLCOneDriveConstants.h"
#import "NSString+SupportedMedia.h"
#import "UIApplication+VLCTopViewController.h"
#import "VLCAppCoordinator.h"
#import "VLCTransferController.h"
#import "VLC-Swift.h"

@interface VLCOneDriveController () <VLCOneDriveDownloaderDelegate, VLCExternalDownloadCanceller>
{
    VLCOneDriveDownloader *_downloader;
    // The identifiers of the downloads in the list of transfers, by item ID
    NSMutableDictionary<NSString *, NSNumber *> *_transferTokens;
    NSUInteger _numberOfFailedDownloads;
    NSString *_lastErrorDescription;
    BOOL _isPaused;
    UIBackgroundTaskIdentifier _backgroundTask;

    VLCOneDriveClient *_client;
    VLCOneDriveLocalFiles *_localFiles;
    VLCOneDriveFolderScanner *_folderScanner;
    NSArray<VLCOneDriveItem *> *_currentItems;
    // The folders leading to the current one, without the root folder
    NSMutableArray<VLCOneDriveItem *> *_folderStack;
    NSUInteger _listingIdentifier;
}

@end

@implementation VLCOneDriveController

+ (VLCCloudStorageController *)sharedInstance
{
    static VLCOneDriveController *sharedInstance = nil;
    static dispatch_once_t pred;

    dispatch_once(&pred, ^{
        sharedInstance = [[VLCOneDriveController alloc] init];
    });

    return sharedInstance;
}

- (instancetype)init
{
    self = [super init];

    if (self) {
        _client = [[VLCOneDriveClient alloc] initWithClientID:kVLCOneDriveClientID];
        _transferTokens = [[NSMutableDictionary alloc] init];
        _backgroundTask = UIBackgroundTaskInvalid;
        _downloader = [[VLCOneDriveDownloader alloc] initWithClient:_client documentsPath:[self documentPath]];
        _downloader.delegate = self;
        [self setupFolderScanner];
        [self setupSession];
        _downloader.isInBackground = [UIApplication sharedApplication].applicationState == UIApplicationStateBackground;

        NSNotificationCenter *notificationCenter = [NSNotificationCenter defaultCenter];
        [notificationCenter addObserver:self
                               selector:@selector(applicationDidEnterBackground:)
                                   name:UIApplicationDidEnterBackgroundNotification
                                 object:nil];
        [notificationCenter addObserver:self
                               selector:@selector(applicationDidBecomeActive:)
                                   name:UIApplicationDidBecomeActiveNotification
                                 object:nil];
    }
    return self;
}

- (void)setupFolderScanner
{
    __weak typeof(self) weakSelf = self;
    VLCOneDriveDownloader *downloader = _downloader;
    _localFiles = [[VLCOneDriveLocalFiles alloc] initWithDocumentsPath:[self documentPath]];
    _folderScanner = [[VLCOneDriveFolderScanner alloc] initWithClient:_client
                                                           localFiles:_localFiles
                                                          isSupported:^BOOL(NSString *name) {
        return [name isSupportedFormat];
    } isQueued:^BOOL(NSString *itemID) {
        return [downloader containsItemWithID:itemID];
    }];
    _folderScanner.changeHandler = ^{
        [weakSelf postDownloadedItemsUpdate];
    };
}

- (void)setupSession
{
    [_folderScanner reset];
    _folderStack = [[NSMutableArray alloc] init];
    _currentItems = @[];
    // Ignore the listing in progress, if any
    _listingIdentifier++;
}

#pragma mark - authentication

- (void)loginWithViewController:(UIViewController *)presentingViewController
{
    _presentingViewController = presentingViewController;

    [_client signInWithAnchor:presentingViewController.view.window completionHandler:^(NSError *error) {
        if (error) {
            [self authFailed:error];
            return;
        }
        APLog(@"VLCOneDriveController: Authentication complete.");
        [self setupSession];
        [self sessionWasUpdated];
        self->_isPaused = NO;
        [self->_downloader fill];
    }];
}

- (void)logout
{
    [_downloader cancelAll];
    [_client signOut];
    [self setupSession];
    [self.delegate mediaListUpdated];
    [self sessionWasUpdated];
    [_presentingViewController.navigationController popViewControllerAnimated:YES];
}

- (NSArray *)currentListFiles
{
    return _currentItems;
}

- (BOOL)isAuthorized
{
    return _client.isSignedIn;
}

- (void)sessionWasUpdated
{
    if (self.delegate) {
        if ([self.delegate respondsToSelector:@selector(sessionWasUpdated)])
            [self.delegate performSelector:@selector(sessionWasUpdated)];
    }
    [[NSNotificationCenter defaultCenter] postNotificationName:VLCOneDriveControllerSessionUpdated object:self];
}

- (void)authFailed:(NSError *)error
{
    APLog(@"VLCOneDriveController: Authentication failure (%@)", error.localizedDescription);

    [self sessionWasUpdated];

    if ([error.domain isEqualToString:NSCocoaErrorDomain] && error.code == NSUserCancelledError)
        return;

    [self showError:error withTitle:NSLocalizedString(@"LOCAL_SERVER_CONNECTION_FAILED_TITLE", nil)];
}

- (void)showError:(NSError *)error withTitle:(NSString *)title
{
    UIAlertController *alertController = [UIAlertController alertControllerWithTitle:title
                                                                             message:error.localizedDescription
                                                                      preferredStyle:UIAlertControllerStyleAlert];
    [alertController addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"BUTTON_OK", nil)
                                                        style:UIAlertActionStyleCancel
                                                      handler:nil]];
    [_presentingViewController presentViewController:alertController animated:YES completion:nil];
}

#pragma mark - listing

- (VLCOneDriveItem *)currentFolder
{
    return _folderStack.lastObject;
}

- (void)openFolder:(VLCOneDriveItem *)folder
{
    [_folderStack addObject:folder];
    [self loadItems];
}

- (BOOL)leaveFolder
{
    if (_folderStack.count == 0)
        return NO;

    [_folderStack removeLastObject];
    [self loadItems];
    return YES;
}

- (void)requestDirectoryListingAtPath:(NSString *)path
{
    [_folderScanner forgetListings];
    [self loadItems];
}

- (void)loadItems
{
    NSUInteger listingIdentifier = ++_listingIdentifier;
    _currentItems = @[];

    [_client loadChildrenOfItemWithID:self.currentFolder.itemID completionHandler:^(NSArray<VLCOneDriveItem *> *items, NSError *error) {
        // Another folder was opened in the meantime
        if (listingIdentifier != self->_listingIdentifier)
            return;

        NSMutableArray<VLCOneDriveItem *> *supportedItems = [[NSMutableArray alloc] init];
        for (VLCOneDriveItem *item in items) {
            if (item.isFolder || [item.name isSupportedFormat])
                [supportedItems addObject:item];
        }
        self->_currentItems = supportedItems;
        [self checkDownloadedFolders];
        [self.delegate mediaListUpdated];

        if (error) {
            [self showError:error withTitle:NSLocalizedString(@"GDRIVE_ERROR_FETCHING_FILES", nil)];
            // The login might have expired
            if (!self.isAuthorized)
                [self sessionWasUpdated];
        }
    }];
}

#pragma - subtitle

- (NSString *)configureSubtitleWithFileName:(NSString *)fileName folderItems:(NSArray *)folderItems
{
    return [self _getFileSubtitleFromServer:[self _searchSubtitle:fileName folderItems:folderItems]];
}

- (NSMutableDictionary *)_searchSubtitle:(NSString *)fileName folderItems:(NSArray *)folderItems
{
    NSMutableDictionary *itemSubtitle = [[NSMutableDictionary alloc] init];

    NSString *urlTemp = [[fileName lastPathComponent] stringByDeletingPathExtension];

    NSPredicate *predicate = [NSPredicate predicateWithFormat:@"name contains[c] %@", urlTemp];
    NSArray *results = [folderItems filteredArrayUsingPredicate:predicate];

    for (VLCOneDriveItem *item in results) {
        if ([item.name isSupportedSubtitleFormat]) {
            itemSubtitle[@"filename"] = item.downloadURL ? item.name : nil;
            itemSubtitle[@"url"] = item.downloadURL;
        }
    }
    return itemSubtitle;
}

- (NSString *)_getFileSubtitleFromServer:(NSMutableDictionary *)itemSubtitle
{
    NSString *fileSubtitlePath = nil;
    if (itemSubtitle[@"filename"]) {
        NSData *receivedSub = [NSData dataWithContentsOfURL:[itemSubtitle objectForKey:@"url"]]; // TODO: fix synchronous load

        NSArray *searchPaths = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
        NSString *directoryPath = searchPaths.firstObject;
        fileSubtitlePath = [directoryPath stringByAppendingPathComponent:[itemSubtitle objectForKey:@"filename"]];

        NSFileManager *fileManager = [NSFileManager defaultManager];
        if (![fileManager fileExistsAtPath:fileSubtitlePath]) {
            //create local subtitle file
            [fileManager createFileAtPath:fileSubtitlePath contents:nil attributes:nil];
            if (![fileManager fileExistsAtPath:fileSubtitlePath]) {
                APLog(@"file creation failed, no data was saved");
                UIAlertController *alertController = [UIAlertController alertControllerWithTitle:NSLocalizedString(@"DISK_FULL", nil)
                                                                                         message:[NSString stringWithFormat:NSLocalizedString(@"DISK_FULL_FORMAT", nil),
                                                                                                  [itemSubtitle objectForKey:@"filename"],
                                                                                                  [[UIDevice currentDevice] model]]
                                                                                  preferredStyle:UIAlertControllerStyleAlert];

                UIAlertAction *okAction = [UIAlertAction actionWithTitle:NSLocalizedString(@"BUTTON_OK", nil)
                                                                   style:UIAlertActionStyleCancel
                                                                 handler:nil];

                [alertController addAction:okAction];
                [[UIApplication sharedApplication].topViewController presentViewController:alertController animated:YES completion:nil];
                return nil;
            }
        }
        [receivedSub writeToFile:fileSubtitlePath atomically:YES];
    }

    return fileSubtitlePath;
}

#pragma mark - file handling

- (BOOL)canPlayAll
{
    return YES;
}

- (void)startDownloadingODItem:(VLCOneDriveItem *)item
{
    if (item == nil)
        return;
    if (item.isFolder)
        return;

    [_downloader addItem:item directoryPath:[self documentPath]];
}

- (NSString *)documentPath
{
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
}

- (int64_t)availableCapacity
{
    NSURL *documentURL = [NSURL fileURLWithPath:[self documentPath]];
    NSDictionary *values = [documentURL resourceValuesForKeys:@[NSURLVolumeAvailableCapacityForImportantUsageKey] error:nil];
    int64_t capacity = [values[NSURLVolumeAvailableCapacityForImportantUsageKey] longLongValue];

    return MAX(capacity - _downloader.remainingSize, 0);
}

#pragma mark - folder download

- (NSProgress *)scanFolder:(VLCOneDriveItem *)folder
         completionHandler:(void (^)(VLCOneDriveFolderScan *, NSError *))completionHandler
{
    // The known content is enough to remove the files on the device
    return [_folderScanner scanFolder:folder
                               reload:![self isItemDownloaded:folder]
                    completionHandler:completionHandler];
}

- (void)downloadFilesOfScan:(VLCOneDriveFolderScan *)scan
{
    [_folderScanner downloadFilesOfScan:scan withDownloader:_downloader];
}

#pragma mark - downloaded files

- (BOOL)isItemDownloaded:(VLCOneDriveItem *)item
{
    if (!item)
        return NO;
    return item.isFolder ? [_folderScanner isFolderDownloaded:item] : [_localFiles isFileDownloaded:item];
}

- (NSURL *)playbackURLOfItem:(VLCOneDriveItem *)item
{
    return [_localFiles playbackURLOfFile:item];
}

- (BOOL)removeDownloadOfItem:(VLCOneDriveItem *)item error:(NSError **)error
{
    BOOL success = [_localFiles removeDownloadsOfFile:item error:error];
    [self downloadedFilesChanged];
    return success;
}

- (BOOL)removeDownloadsOfScan:(VLCOneDriveFolderScan *)scan error:(NSError **)error
{
    BOOL success = [_folderScanner removeDownloadsOfScan:scan error:error];
    [self downloadedFilesChanged];
    return success;
}

- (void)checkDownloadedFolders
{
    NSMutableArray<VLCOneDriveItem *> *folders = [[NSMutableArray alloc] init];
    for (VLCOneDriveItem *item in _currentItems) {
        if (item.isFolder)
            [folders addObject:item];
    }
    [_folderScanner checkFolders:folders];
}

- (void)downloadedFilesChanged
{
    // The media library looks for missing files as well
    // FIXME: Replace notifications by cleaner observers
    [[NSNotificationCenter defaultCenter] postNotificationName:NSNotification.VLCNewFileAddedNotification
                                                        object:self];
    [self postDownloadedItemsUpdate];
    [self checkDownloadedFolders];
}

- (void)postDownloadedItemsUpdate
{
    [[NSNotificationCenter defaultCenter] postNotificationName:VLCOneDriveControllerDownloadedItemsUpdated object:self];
}

#pragma mark - background
#pragma mark - background

- (void)restoreDownloads
{
    [_downloader start];
}

- (BOOL)handleEventsForBackgroundURLSession:(NSString *)identifier completionHandler:(void (^)(void))completionHandler
{
    if (![identifier isEqualToString:VLCOneDriveDownloader.sessionIdentifier])
        return NO;

    [_downloader handleBackgroundEventsWithCompletionHandler:completionHandler];
    return YES;
}

- (void)applicationDidEnterBackground:(NSNotification *)notification
{
    _downloader.isInBackground = YES;

    [self endBackgroundTask];
    _backgroundTask = [[UIApplication sharedApplication] beginBackgroundTaskWithName:@"OneDrive" expirationHandler:^{
        [self endBackgroundTask];
    }];
    [_downloader fillWithCompletionHandler:^{
        [self endBackgroundTask];
    }];
}

- (void)endBackgroundTask
{
    if (_backgroundTask == UIBackgroundTaskInvalid)
        return;

    [[UIApplication sharedApplication] endBackgroundTask:_backgroundTask];
    _backgroundTask = UIBackgroundTaskInvalid;
}

- (void)applicationDidBecomeActive:(NSNotification *)notification
{
    _downloader.isInBackground = NO;
    [_downloader fill];
    [self showFailedDownloads];
}

#pragma mark - downloader delegate

- (VLCTransferController *)transferController
{
    return [VLCAppCoordinator sharedInstance].transferController;
}

- (void)downloadAddedWithItemID:(NSString *)itemID name:(NSString *)name
{
    _transferTokens[itemID] = @([self.transferController startExternalDownloadWithName:name canceller:self]);
}

- (void)downloadProgressedWithItemID:(NSString *)itemID receivedBytes:(int64_t)receivedBytes expectedBytes:(int64_t)expectedBytes
{
    [self.transferController updateExternalDownload:_transferTokens[itemID].unsignedIntegerValue
                                      receivedBytes:receivedBytes
                                      expectedBytes:expectedBytes];
}

- (void)downloadFinishedWithItemID:(NSString *)itemID filePath:(NSString *)filePath
{
    [self.transferController finishExternalDownload:_transferTokens[itemID].unsignedIntegerValue filePath:filePath];
    [self removeTransferOfItemWithID:itemID];

    UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, NSLocalizedString(@"GDRIVE_DOWNLOAD_SUCCESSFUL", nil));
    [self downloadedFilesChanged];
}

- (void)downloadFailedWithItemID:(NSString *)itemID error:(NSError *)error
{
    APLog(@"VLCOneDriveController: Download failed (%@)", error.localizedDescription);
    [self.transferController failExternalDownload:_transferTokens[itemID].unsignedIntegerValue
                                 errorDescription:error.localizedDescription];
    _numberOfFailedDownloads++;
    _lastErrorDescription = error.localizedDescription;
    [self removeTransferOfItemWithID:itemID];
}

- (void)downloadCancelledWithItemID:(NSString *)itemID
{
    [self.transferController cancelExternalDownload:_transferTokens[itemID].unsignedIntegerValue];
    [self removeTransferOfItemWithID:itemID];
}

- (void)downloadsPausedWithError:(NSError *)error
{
    [self sessionWasUpdated];
    if (_isPaused)
        return;
    _isPaused = YES;
    _lastErrorDescription = error.localizedDescription;
    [self showFailedDownloads];
}

- (void)removeTransferOfItemWithID:(NSString *)itemID
{
    [_transferTokens removeObjectForKey:itemID];
    if (_transferTokens.count == 0)
        [self showFailedDownloads];
}

- (void)cancelExternalDownloadWithToken:(NSUInteger)token
{
    NSString *itemID = [_transferTokens allKeysForObject:@(token)].firstObject;
    if (itemID)
        [_downloader cancelItemWithID:itemID];
}

/// Waits until all the downloads are done and the user is there to see the alert.
- (void)showFailedDownloads
{
    if (!_lastErrorDescription || (_transferTokens.count > 0 && !_isPaused))
        return;
    if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive)
        return;

    NSString *message = _lastErrorDescription;
    if (_numberOfFailedDownloads > 0) {
        message = [NSString stringWithFormat:NSLocalizedString(@"ONEDRIVE_DOWNLOADS_FAILED", nil),
                   (unsigned long)_numberOfFailedDownloads, _lastErrorDescription];
    }
    _numberOfFailedDownloads = 0;
    _lastErrorDescription = nil;

    UIAlertController *alertController = [UIAlertController alertControllerWithTitle:NSLocalizedString(@"GDRIVE_ERROR_DOWNLOADING_FILE", nil)
                                                                             message:message
                                                                      preferredStyle:UIAlertControllerStyleAlert];
    [alertController addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"BUTTON_OK", nil)
                                                        style:UIAlertActionStyleCancel
                                                      handler:nil]];
    [[UIApplication sharedApplication].topViewController presentViewController:alertController animated:YES completion:nil];
}

@end
