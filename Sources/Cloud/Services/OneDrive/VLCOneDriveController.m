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
#import <OneDriveSDK.h>
#import "VLCActivityManager.h"
#import "VLC-Swift.h"

/// A OneDrive item along with the local folder it belongs to. For a folder, that is its own local folder.
@interface VLCOneDriveDownload : NSObject

@property (nonatomic, readonly) ODItem *item;
@property (nonatomic, readonly) NSString *directoryPath;

- (instancetype)initWithItem:(ODItem *)item directoryPath:(NSString *)directoryPath;

@end

@implementation VLCOneDriveDownload

- (instancetype)initWithItem:(ODItem *)item directoryPath:(NSString *)directoryPath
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

    ODClient *_oneDriveClient;
    NSMutableArray *_currentItems;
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
        _oneDriveClient = [ODClient loadCurrentClient];
        [self setupSession];
    }
    return self;
}

- (void)setupSession
{
    _parentItem = nil;
    _currentItem  = nil;
    _rootItemID = nil;
    _currentItems = [[NSMutableArray alloc] init];
}

#pragma mark - authentication

- (BOOL)activeSession
{
    return _oneDriveClient != nil;
}

- (void)loginWithViewController:(UIViewController *)presentingViewController
{
    _presentingViewController = presentingViewController;

    [[UINavigationBar appearance] setPrefersLargeTitles:NO];

    [ODClient authenticatedClientWithCompletion:^(ODClient *client, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [VLCAppearanceManager setupAppearanceWithTheme:PresentationTheme.current];
        });
        if (error) {
            [self authFailed:error];
            return;
        }
        self->_oneDriveClient = client;
        [self authSuccess];

        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.delegate) {
                if ([self.delegate respondsToSelector:@selector(sessionWasUpdated)])
                    [self.delegate performSelector:@selector(sessionWasUpdated)];
            }
        });
    }];
}

- (void)logout
{
    [_pendingDownloads removeAllObjects];
    [_oneDriveClient signOutWithCompletion:^(NSError *error) {
        NSUbiquitousKeyValueStore *ubiquitousStore = [NSUbiquitousKeyValueStore defaultStore];
        [ubiquitousStore removeObjectForKey:kVLCStoreOneDriveCredentials];
        [ubiquitousStore synchronize];
        self->_oneDriveClient = nil;
        self->_currentItem  = nil;
        self->_currentItems = nil;
        self->_rootItemID = nil;
        self->_parentItem = nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.delegate) {
                [self.delegate performSelector:@selector(mediaListUpdated)];
            }
            if (self->_presentingViewController) {
                [self->_presentingViewController.navigationController popViewControllerAnimated:YES];
            }
        });
    }];
}

- (NSArray *)currentListFiles
{
    return [_currentItems copy];
}

- (BOOL)isAuthorized
{
    return _oneDriveClient != nil;
}

- (void)sessionWasUpdated
{
    if (self.delegate) {
        if ([self.delegate respondsToSelector:@selector(sessionWasUpdated)])
            [self.delegate performSelector:@selector(sessionWasUpdated)];
    }
    [[NSNotificationCenter defaultCenter] postNotificationName:VLCOneDriveControllerSessionUpdated object:self];
}

- (void)authSuccess
{
    APLog(@"VLCOneDriveController: Authentication complete.");

    [self setupSession];

    dispatch_async(dispatch_get_main_queue(), ^{
        [self sessionWasUpdated];
    });
}

- (void)authFailed:(NSError *)error
{
    APLog(@"VLCOneDriveController: Authentication failure.");

    dispatch_async(dispatch_get_main_queue(), ^{
        [self sessionWasUpdated];

        if (error.isAuthCanceledError || !self.presentingViewController) {
            return;
        }

        UIAlertController *alertController = [UIAlertController alertControllerWithTitle:@"OneDrive"
                                                                                 message:NSLocalizedString(@"LOCAL_SERVER_CONNECTION_FAILED_TITLE", nil)
                                                                          preferredStyle:UIAlertControllerStyleAlert];
        [alertController addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"BUTTON_OK", nil)
                                                            style:UIAlertActionStyleCancel
                                                          handler:nil]];
        [self.presentingViewController presentViewController:alertController animated:YES completion:nil];
    });
}

#pragma mark - listing

- (void)requestDirectoryListingAtPath:(NSString *)path
{
    [self loadODItems];
}

- (void)prepareODItems:(NSArray<ODItem *> *)items
{
    for (ODItem *item in items) {
        if (!_rootItemID) {
            _rootItemID = item.parentReference.id;
        }

        if (![_currentItems containsObject:item.id] && ([item.name isSupportedFormat] || item.folder)) {
            [_currentItems addObject:item];
        }
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.delegate) {
            [self.delegate performSelector:@selector(mediaListUpdated)];
        }
    });

}

- (void)loadODItemsContinueWithRequest:(ODChildrenCollectionRequest *)request
                                itemID:(NSString *)itemID
                                result:(NSMutableArray *)result
                     completionHandler:(void (^)(void))completionHandler
{
    __weak typeof(self) weakSelf = self;
    [request getWithCompletion:^(ODCollection *response,
                                 ODChildrenCollectionRequest *nextRequest, NSError *error) {
        if (!error) {
            [result addObjectsFromArray:response.value];
            if (nextRequest != NULL) {
                [weakSelf loadODItemsContinueWithRequest:nextRequest
                                                  itemID:itemID
                                                  result:result
                                       completionHandler:completionHandler];
            } else {
                [weakSelf sendMediaListUpdateWithContent:result
                                       completionHandler:completionHandler];
            }
        } else {
            [weakSelf handleLoadODItemErrorWithError:error itemID:itemID];
        }
    }];
}

- (void)loadODItemsWithCompletionHandler:(void (^)(void))completionHandler
{
    NSString *itemID = _currentItem ? _currentItem.id : @"root";
    ODChildrenCollectionRequest * request = [[[[_oneDriveClient drive] items:itemID] children] request];
    NSMutableArray<ODItem *> *requestContent = [[NSMutableArray alloc] init];

    // Clear all current
    [_currentItems removeAllObjects];

    __weak typeof(self) weakSelf = self;

    [request getWithCompletion:^(ODCollection *response, ODChildrenCollectionRequest *nextRequest, NSError *error) {
        if (!error) {
            [requestContent addObjectsFromArray:response.value];
            if (nextRequest != NULL) {
                [weakSelf loadODItemsContinueWithRequest:nextRequest
                                                  itemID:itemID
                                                  result:requestContent
                                       completionHandler:completionHandler];
            } else {
                [weakSelf sendMediaListUpdateWithContent:requestContent
                                       completionHandler:completionHandler];
            }
        } else {
            [weakSelf handleLoadODItemErrorWithError:error itemID:itemID];
        }
    }];
}

- (void)sendMediaListUpdateWithContent:(NSArray *)content completionHandler:(void (^)(void))completionHandler
{
    [self prepareODItems:content];
    if (completionHandler) {
        completionHandler();
    }
}

- (void)handleLoadODItemErrorWithError:(NSError *)error itemID:(NSString *)itemID
{
    __weak typeof(self) weakSelf = self;

    UIAlertController *alertController = [UIAlertController alertControllerWithTitle:[error localizedFailureReason]
                                                                             message:[error localizedDescription]
                                                                      preferredStyle:UIAlertControllerStyleAlert];

    UIAlertAction *okAction = [UIAlertAction actionWithTitle:NSLocalizedString(@"BUTTON_OK", nil)
                                                       style:UIAlertActionStyleCancel
                                                     handler:^(UIAlertAction *alertAction) {
                                                         if (weakSelf.presentingViewController && [itemID isEqualToString:@"root"]) {
                                                             [weakSelf logout];
                                                         }
                                                     }];

    [alertController addAction:okAction];

    if (weakSelf.presentingViewController) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf.presentingViewController presentViewController:alertController animated:YES completion:nil];
        });
    }
}

- (void)loadODParentItem
{
    NSString *parentID = _parentItem.id ? _parentItem.id : @"root";

    ODItemRequest *request = [[[_oneDriveClient drive] items:parentID] request];

    __weak typeof(self) weakSelf = self;

    [request getWithCompletion:^(ODItem *response, NSError *error) {
        if (!error) {
            weakSelf.parentItem = response;
        } else {
            [weakSelf handleLoadODItemErrorWithError:error itemID:parentID];
        }
    }];
}

- (void)loadODItems
{
    [self loadODItemsWithCompletionHandler:nil];
}

- (void)loadThumbnails:(NSArray<ODItem *> *)items
{
    for (ODItem *item in items) {
        if ([item thumbnails:0]) {
            [[[[[_oneDriveClient.drive items:item.id] thumbnails:@"0"] small] contentRequest]
             downloadWithCompletion:^(NSURL *location, NSURLResponse *response, NSError *error) {
                 if (!error) {
                 }
             }];
        }
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.delegate) {
            [self.delegate performSelector:@selector(mediaListUpdated)];
        }
    });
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

    for (ODItem *item in results) {
        if ([item.name isSupportedSubtitleFormat]) {
            [itemSubtitle setObject:item.name forKey:@"filename"];
            [itemSubtitle setObject:[NSURL URLWithString:item.dictionaryFromItem[@"@content.downloadUrl"]] forKey:@"url"];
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

- (void)startDownloadingODItem:(ODItem *)item
{
    if (item == nil)
        return;
    if (item.folder)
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

- (NSProgress *)scanFolder:(ODItem *)folder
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
- (NSString *)localDirectoryPathForFolder:(ODItem *)folder
{
    NSString *directoryPath = [self documentPath];

    // The path of the parent is percent-encoded and looks like "/drive/root:/Videos/Some%20Show"
    NSString *parentPath = folder.parentReference.path;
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

    ODChildrenCollectionRequest *request = [[[[_oneDriveClient drive] items:folder.item.id] children] request];
    [self loadChildrenWithRequest:request
                         children:[[NSMutableArray alloc] init]
                         progress:progress
                completionHandler:^(NSArray<ODItem *> *children, NSError *error) {
        if (error) {
            completionHandler(nil, error);
            return;
        }

        NSArray *sortedChildren = [children sortedArrayUsingComparator:^NSComparisonResult(ODItem *first, ODItem *second) {
            return [first.name localizedStandardCompare:second.name];
        }];
        NSMutableArray<VLCOneDriveDownload *> *subfolders = [[NSMutableArray alloc] init];
        for (ODItem *item in sortedChildren) {
            if (item.folder) {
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

- (void)loadChildrenWithRequest:(ODChildrenCollectionRequest *)request
                       children:(NSMutableArray<ODItem *> *)children
                       progress:(NSProgress *)progress
              completionHandler:(void (^)(NSArray<ODItem *> *children, NSError *error))completionHandler
{
    [request getWithCompletion:^(ODCollection *response, ODChildrenCollectionRequest *nextRequest, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (progress.isCancelled)
                return;

            if (error) {
                completionHandler(nil, error);
                return;
            }

            [children addObjectsFromArray:response.value];
            if (nextRequest) {
                [self loadChildrenWithRequest:nextRequest
                                     children:children
                                     progress:progress
                            completionHandler:completionHandler];
            } else {
                completionHandler(children, nil);
            }
        });
    }];
}

- (void)addItem:(ODItem *)item inDirectory:(NSString *)directoryPath toScan:(VLCOneDriveFolderScan *)scan
{
    if ([self isItemWaitingForDownload:item] || [self isItem:item inDirectory:directoryPath]) {
        scan.numberOfExistingFiles++;
        return;
    }
    [scan.downloads addObject:[[VLCOneDriveDownload alloc] initWithItem:item directoryPath:directoryPath]];
}

- (BOOL)isItemWaitingForDownload:(ODItem *)item
{
    if ([_currentDownload.item.id isEqualToString:item.id])
        return YES;

    for (VLCOneDriveDownload *download in _pendingDownloads) {
        if ([download.item.id isEqualToString:item.id])
            return YES;
    }
    return NO;
}

/// Also finds a file which was renamed by -createPotentialPathFrom:, as "Movie_1.mkv" for example.
- (BOOL)isItem:(ODItem *)item inDirectory:(NSString *)directoryPath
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
    ODItem *item = download.item;
    [self downloadStarted];
    ODURLSessionDownloadTask *task = [[[_oneDriveClient.drive items:item.id] contentRequest]
     downloadWithCompletion:^(NSURL *filePath, NSURLResponse *response, NSError *error) {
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
    task.progress.totalUnitCount = item.size;
    [self showProgress:task.progress];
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
            [self progressUpdatedTo:progress.fractionCompleted receivedDataSize:progress.completedUnitCount expectedDownloadSize:progress.totalUnitCount];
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
