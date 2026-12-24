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
#import "VLCActivityManager.h"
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

@interface VLCOneDriveController ()
{
    // The download state is only accessed on the main thread
    NSMutableArray<VLCOneDriveDownload *> *_pendingDownloads;
    VLCOneDriveDownload *_currentDownload;
    NSUInteger _numberOfFailedDownloads;
    NSString *_lastErrorDescription;
    BOOL _idleTimerDisabled;
    NSProgress *_progress;

    CGFloat _averageSpeed;
    CGFloat _fileSize;
    NSTimeInterval _startDL;
    NSTimeInterval _lastStatsUpdate;

    VLCOneDriveClient *_client;
    NSArray<VLCOneDriveItem *> *_currentItems;
    // The folders leading to the current one, without the root folder
    NSMutableArray<VLCOneDriveItem *> *_folderStack;
    NSUInteger _listingIdentifier;
}

@end

static void *ProgressObserverContext = &ProgressObserverContext;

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
    }];
}

- (void)logout
{
    [_pendingDownloads removeAllObjects];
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

    [self enqueueDownloads:@[[[VLCOneDriveDownload alloc] initWithItem:item directoryPath:[self documentPath]]]];
}

- (NSString *)documentPath
{
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
}

- (void)enqueueDownloads:(NSArray<VLCOneDriveDownload *> *)downloads
{
    if (!_pendingDownloads)
        _pendingDownloads = [[NSMutableArray alloc] init];
    [_pendingDownloads addObjectsFromArray:downloads];

    [self _triggerNextDownload];
}

- (int64_t)availableCapacity
{
    NSURL *documentURL = [NSURL fileURLWithPath:[self documentPath]];
    NSDictionary *values = [documentURL resourceValuesForKeys:@[NSURLVolumeAvailableCapacityForImportantUsageKey] error:nil];
    int64_t capacity = [values[NSURLVolumeAvailableCapacityForImportantUsageKey] longLongValue];

    for (VLCOneDriveDownload *download in _pendingDownloads) {
        capacity -= download.item.size;
    }
    if (_currentDownload)
        capacity -= _currentDownload.item.size;
    return MAX(capacity, 0);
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
    NSString *directoryPath = [self documentPath];

    // The path of the parent is percent-encoded and looks like "/drive/root:/Videos/Some%20Show"
    NSString *parentPath = folder.parentPath;
    NSRange rootRange = [parentPath rangeOfString:@"root:"];
    if (parentPath && rootRange.location != NSNotFound) {
        NSString *relativePath = [parentPath substringFromIndex:NSMaxRange(rootRange)];
        for (NSString *component in [relativePath componentsSeparatedByString:@"/"]) {
            directoryPath = [self pathByAppendingName:component.stringByRemovingPercentEncoding ?: component
                                               toPath:directoryPath];
        }
    }
    return [self pathByAppendingName:folder.name toPath:directoryPath];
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
    if ([self isItemWaitingForDownload:item] || [self isItem:item inDirectory:directoryPath]) {
        scan.numberOfExistingFiles++;
        return;
    }
    [scan.downloads addObject:[[VLCOneDriveDownload alloc] initWithItem:item directoryPath:directoryPath]];
}

- (BOOL)isItemWaitingForDownload:(VLCOneDriveItem *)item
{
    if ([_currentDownload.item.itemID isEqualToString:item.itemID])
        return YES;

    for (VLCOneDriveDownload *download in _pendingDownloads) {
        if ([download.item.itemID isEqualToString:item.itemID])
            return YES;
    }
    return NO;
}

/// Also finds a file which was renamed by -createPotentialPathFrom:, as "Movie_1.mkv" for example.
- (BOOL)isItem:(VLCOneDriveItem *)item inDirectory:(NSString *)directoryPath
{
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSString *path = [self pathByAppendingName:item.name toPath:directoryPath];
    NSString *basePath = path.stringByDeletingPathExtension;

    for (NSUInteger x = 1; x <= 100; x++) {
        NSDictionary *attributes = [fileManager attributesOfItemAtPath:path error:nil];
        if (!attributes)
            return NO;
        if (attributes.fileSize == (unsigned long long)item.size)
            return YES;
        path = [NSString stringWithFormat:@"%@_%lu.%@", basePath, (unsigned long)x, item.name.pathExtension];
    }
    return NO;
}

- (void)downloadFilesOfScan:(VLCOneDriveFolderScan *)scan
{
    [self enqueueDownloads:scan.downloads];
}

#pragma mark - download queue

- (void)downloadODItem:(VLCOneDriveDownload *)download
{
    VLCOneDriveItem *item = download.item;
    [self downloadStarted];
    NSProgress *progress = [_client downloadItem:item completionHandler:^(NSURL *filePath, NSError *error) {
        // The temporary file is gone once this block returns, so it needs to be moved right away
        NSError *downloadError = error;
        if (!downloadError) {
            NSFileManager *fileManager = [NSFileManager defaultManager];
            NSError *fileError;
            NSString *newFilePath = [self createPotentialPathFrom:[self pathByAppendingName:item.name
                                                                                     toPath:download.directoryPath]];
            if (![fileManager createDirectoryAtPath:download.directoryPath
                        withIntermediateDirectories:YES
                                         attributes:nil
                                              error:&fileError]
                || ![fileManager moveItemAtURL:filePath
                                         toURL:[NSURL fileURLWithPath:newFilePath]
                                         error:&fileError]) {
                downloadError = fileError;
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (downloadError) {
                [self downloadFailedWithErrorDescription:downloadError.localizedDescription];
            }
            [self downloadEndedWithSuccess:downloadError == nil];
        });
    }];
    [self showProgress:progress];
}

- (void)_triggerNextDownload
{
    if (_currentDownload)
        return;

    if (_pendingDownloads.count == 0) {
        [self downloadQueueFinished];
        return;
    }

    if (!_idleTimerDisabled) {
        // iOS suspends the downloads when the device locks itself
        _idleTimerDisabled = YES;
        [[VLCActivityManager defaultManager] disableIdleTimer];
    }

    _currentDownload = _pendingDownloads.firstObject;
    [_pendingDownloads removeObjectAtIndex:0];
    [self downloadODItem:_currentDownload];

    if ([self.delegate respondsToSelector:@selector(numberOfFilesWaitingToBeDownloadedChanged)])
        [self.delegate numberOfFilesWaitingToBeDownloadedChanged];
}

- (void)downloadQueueFinished
{
    if (_idleTimerDisabled) {
        _idleTimerDisabled = NO;
        [[VLCActivityManager defaultManager] activateIdleTimer];
    }

    if (_numberOfFailedDownloads == 0)
        return;

    NSString *message = [NSString stringWithFormat:NSLocalizedString(@"ONEDRIVE_DOWNLOADS_FAILED", nil),
                         (unsigned long)_numberOfFailedDownloads, _lastErrorDescription ?: @""];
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

- (void)downloadStarted
{
    _startDL = [NSDate timeIntervalSinceReferenceDate];
    if ([self.delegate respondsToSelector:@selector(operationWithProgressInformationStarted)])
        [self.delegate operationWithProgressInformationStarted];
}

- (void)downloadEndedWithSuccess:(BOOL)success
{
    if (success) {
        UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, NSLocalizedString(@"GDRIVE_DOWNLOAD_SUCCESSFUL", nil));
    }

    if ([self.delegate respondsToSelector:@selector(operationWithProgressInformationStopped)])
        [self.delegate operationWithProgressInformationStopped];

    // FIXME: Replace notifications by cleaner observers
    [[NSNotificationCenter defaultCenter] postNotificationName:NSNotification.VLCNewFileAddedNotification
                                                        object:self];
    [self hideProgress];
    _currentDownload = nil;
    [self _triggerNextDownload];
}

- (void)downloadFailedWithErrorDescription:(NSString *)description
{
    APLog(@"VLCOneDriveController: Download failed (%@)", description);
    _numberOfFailedDownloads++;
    _lastErrorDescription = description;
}

- (void)showProgress:(NSProgress *)progress
{
    _progress = progress;
    [progress addObserver:self forKeyPath:NSStringFromSelector(@selector(fractionCompleted)) options:0 context:ProgressObserverContext];
}

- (void)hideProgress
{
    if (_progress) {
        [_progress removeObserver:self forKeyPath:NSStringFromSelector(@selector(fractionCompleted)) context:ProgressObserverContext];
        _progress = nil;
    }
}

- (void)progressUpdatedTo:(CGFloat)percentage receivedDataSize:(CGFloat)receivedDataSize expectedDownloadSize:(CGFloat)expectedDownloadSize
{
    [self progressUpdated:percentage];
    [self calculateRemainingTime:receivedDataSize expectedDownloadSize:expectedDownloadSize];
}

- (void)progressUpdated:(CGFloat)progress
{
    if ([self.delegate respondsToSelector:@selector(currentProgressInformation:)])
        [self.delegate currentProgressInformation:progress];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context
{
    if (context == ProgressObserverContext) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSProgress *progress = object;
            // The completed unit count only changes once the download is done
            [self progressUpdatedTo:progress.fractionCompleted
                   receivedDataSize:progress.fractionCompleted * progress.totalUnitCount
               expectedDownloadSize:progress.totalUnitCount];
        });
    } else {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
    }
}

- (void)calculateRemainingTime:(CGFloat)receivedDataSize expectedDownloadSize:(CGFloat)expectedDownloadSize
{
    CGFloat lastSpeed = receivedDataSize / ([NSDate timeIntervalSinceReferenceDate] - _startDL);
    CGFloat smoothingFactor = 0.005;
    _averageSpeed = isnan(_averageSpeed) ? lastSpeed : smoothingFactor * lastSpeed + (1 - smoothingFactor) * _averageSpeed;

    CGFloat RemainingInSeconds = (expectedDownloadSize - receivedDataSize)/_averageSpeed;

    NSDate *date = [NSDate dateWithTimeIntervalSince1970:RemainingInSeconds];
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    [formatter setDateFormat:@"HH:mm:ss"];
    [formatter setTimeZone:[NSTimeZone timeZoneForSecondsFromGMT:0]];

    NSString  *remaingTime = [formatter stringFromDate:date];
    if ([self.delegate respondsToSelector:@selector(updateRemainingTime:)])
        [self.delegate updateRemainingTime:remaingTime];
}

@end
