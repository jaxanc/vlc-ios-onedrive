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

/// A OneDrive item along with the local folder it belongs to. For a folder, that is its own local folder.
@interface VLCOneDriveDownload : NSObject

@property (nonatomic, readonly) VLCOneDriveItem *item;
@property (nonatomic, readonly) NSString *directoryPath;

- (instancetype)initWithItem:(VLCOneDriveItem *)item directoryPath:(NSString *)directoryPath;

@end

@implementation VLCOneDriveDownload

- (instancetype)initWithItem:(VLCOneDriveItem *)item directoryPath:(NSString *)directoryPath
{
    self = [super init];
    if (self) {
        _item = item;
        _directoryPath = [directoryPath copy];
    }
    return self;
}

@end

@interface VLCOneDriveFolderScan ()

@property (nonatomic, readonly) NSMutableArray<VLCOneDriveDownload *> *downloads;
@property (nonatomic, readwrite) NSUInteger numberOfExistingFiles;

@end

@implementation VLCOneDriveFolderScan

- (instancetype)init
{
    self = [super init];
    if (self) {
        _downloads = [[NSMutableArray alloc] init];
    }
    return self;
}

- (NSUInteger)numberOfNewFiles
{
    return _downloads.count;
}

- (int64_t)sizeOfNewFiles
{
    int64_t size = 0;
    for (VLCOneDriveDownload *download in _downloads) {
        size += download.item.size;
    }
    return size;
}

@end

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
        [self setupSession];

        _transferTokens = [[NSMutableDictionary alloc] init];
        _backgroundTask = UIBackgroundTaskInvalid;
        _downloader = [[VLCOneDriveDownloader alloc] initWithClient:_client documentsPath:[self documentPath]];
        _downloader.delegate = self;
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

- (void)setupSession
{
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
    NSProgress *progress = [NSProgress progressWithTotalUnitCount:-1];
    VLCOneDriveFolderScan *scan = [[VLCOneDriveFolderScan alloc] init];
    VLCOneDriveDownload *root = [[VLCOneDriveDownload alloc] initWithItem:folder
                                                            directoryPath:[self localDirectoryPathForFolder:folder]];
    [self scanNextFolderOf:[NSMutableArray arrayWithObject:root]
                      scan:scan
                  progress:progress
         completionHandler:completionHandler];
    return progress;
}

/// Mirrors the location in OneDrive, so that a folder ends up in the same place on the device
/// regardless of whether it was downloaded on its own or as a part of its parent folder.
- (NSString *)localDirectoryPathForFolder:(VLCOneDriveItem *)folder
{
    return [self pathByAppendingName:folder.name toPath:[self localParentDirectoryPathOfItem:folder]];
}

- (NSString *)localParentDirectoryPathOfItem:(VLCOneDriveItem *)item
{
    NSString *directoryPath = [self documentPath];

    // The path of the parent is percent-encoded and looks like "/drive/root:/Videos/Some%20Show"
    NSString *parentPath = item.parentPath;
    NSRange rootRange = [parentPath rangeOfString:@"root:"];
    if (parentPath && rootRange.location != NSNotFound) {
        NSString *relativePath = [parentPath substringFromIndex:NSMaxRange(rootRange)];
        for (NSString *component in [relativePath componentsSeparatedByString:@"/"]) {
            directoryPath = [self pathByAppendingName:component.stringByRemovingPercentEncoding ?: component
                                               toPath:directoryPath];
        }
    }
    return directoryPath;
}

- (NSString *)pathByAppendingName:(NSString *)name toPath:(NSString *)path
{
    // Never leave the documents folder, whatever the server sends
    name = [name stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    if (name.length == 0 || [name isEqualToString:@"."] || [name isEqualToString:@".."])
        return path;
    return [path stringByAppendingPathComponent:name];
}

- (void)scanNextFolderOf:(NSMutableArray<VLCOneDriveDownload *> *)folders
                    scan:(VLCOneDriveFolderScan *)scan
                progress:(NSProgress *)progress
       completionHandler:(void (^)(VLCOneDriveFolderScan *, NSError *))completionHandler
{
    VLCOneDriveDownload *folder = folders.firstObject;
    if (!folder) {
        completionHandler(scan, nil);
        return;
    }
    [folders removeObjectAtIndex:0];

    [_client loadChildrenOfItemWithID:folder.item.itemID completionHandler:^(NSArray<VLCOneDriveItem *> *children, NSError *error) {
        if (progress.isCancelled)
            return;

        if (error) {
            completionHandler(nil, error);
            return;
        }

        NSArray *sortedChildren = [children sortedArrayUsingComparator:^NSComparisonResult(VLCOneDriveItem *first, VLCOneDriveItem *second) {
            return [first.name localizedStandardCompare:second.name];
        }];
        NSMutableArray<VLCOneDriveDownload *> *subfolders = [[NSMutableArray alloc] init];
        for (VLCOneDriveItem *item in sortedChildren) {
            if (item.isFolder) {
                NSString *path = [self pathByAppendingName:item.name toPath:folder.directoryPath];
                [subfolders addObject:[[VLCOneDriveDownload alloc] initWithItem:item directoryPath:path]];
            } else if ([item.name isSupportedFormat]) {
                [self addItem:item inDirectory:folder.directoryPath toScan:scan];
            }
        }
        // Depth first, to download one season after the other
        [folders insertObjects:subfolders atIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, subfolders.count)]];

        [self scanNextFolderOf:folders scan:scan progress:progress completionHandler:completionHandler];
    }];
}

- (void)addItem:(VLCOneDriveItem *)item inDirectory:(NSString *)directoryPath toScan:(VLCOneDriveFolderScan *)scan
{
    if ([_downloader containsItemWithID:item.itemID] || [self pathsOfItem:item inDirectory:directoryPath].count > 0) {
        scan.numberOfExistingFiles++;
        return;
    }
    [scan.downloads addObject:[[VLCOneDriveDownload alloc] initWithItem:item directoryPath:directoryPath]];
}

/// Also finds files which were renamed to not replace another one, as "Movie_1.mkv" for example.
- (NSArray<NSString *> *)pathsOfItem:(VLCOneDriveItem *)item inDirectory:(NSString *)directoryPath
{
    NSMutableArray<NSString *> *paths = [[NSMutableArray alloc] init];
    NSString *path = [self pathByAppendingName:item.name toPath:directoryPath];
    NSString *basePath = path.stringByDeletingPathExtension;

    for (NSUInteger x = 1; x <= 10; x++) {
        NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
        if ([attributes.fileType isEqualToString:NSFileTypeRegular] && attributes.fileSize == (unsigned long long)item.size)
            [paths addObject:path];
        path = [NSString stringWithFormat:@"%@_%lu.%@", basePath, (unsigned long)x, item.name.pathExtension];
    }
    return paths;
}

- (void)downloadFilesOfScan:(VLCOneDriveFolderScan *)scan
{
    for (VLCOneDriveDownload *download in scan.downloads) {
        [_downloader addItem:download.item directoryPath:download.directoryPath];
    }
}

#pragma mark - downloaded files

/// A file is in the documents folder if it was downloaded on its own, or else in the same folder as in OneDrive.
- (NSSet<NSString *> *)localPathsOfItem:(VLCOneDriveItem *)item
{
    if (!item || item.isFolder)
        return [NSSet set];

    NSMutableSet<NSString *> *paths = [[NSMutableSet alloc] init];
    [paths addObjectsFromArray:[self pathsOfItem:item inDirectory:[self documentPath]]];
    [paths addObjectsFromArray:[self pathsOfItem:item inDirectory:[self localParentDirectoryPathOfItem:item]]];
    return paths;
}

- (BOOL)isItemDownloaded:(VLCOneDriveItem *)item
{
    return [self localPathsOfItem:item].count > 0;
}

- (BOOL)removeDownloadOfItem:(VLCOneDriveItem *)item error:(NSError **)error
{
    BOOL success = YES;
    for (NSString *path in [self localPathsOfItem:item]) {
        if ([[NSFileManager defaultManager] removeItemAtPath:path error:error])
            [self removeEmptyDirectoriesFrom:path.stringByDeletingLastPathComponent];
        else
            success = NO;
    }

    // The media library looks for missing files as well
    [[NSNotificationCenter defaultCenter] postNotificationName:NSNotification.VLCNewFileAddedNotification
                                                        object:self];
    return success;
}

- (void)removeEmptyDirectoriesFrom:(NSString *)directoryPath
{
    NSString *documentPrefix = [[self documentPath] stringByAppendingString:@"/"];
    // rmdir() fails if the directory isn't empty
    while ([directoryPath hasPrefix:documentPrefix] && rmdir(directoryPath.fileSystemRepresentation) == 0) {
        directoryPath = directoryPath.stringByDeletingLastPathComponent;
    }
}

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
    // FIXME: Replace notifications by cleaner observers
    [[NSNotificationCenter defaultCenter] postNotificationName:NSNotification.VLCNewFileAddedNotification
                                                        object:self];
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
