/*****************************************************************************
 * VLCOneDriveController.h
 * VLC for iOS
 *****************************************************************************
 * Copyright (c) 2014-2019 VideoLAN. All rights reserved.
 * $Id$
 *
 * Authors: Felix Paul Kühne <fkuehne # videolan.org>
 *
 * Refer to the COPYING file of the official project for license.
 *****************************************************************************/

#import "VLCOneDriveTableViewController.h"

#define VLCOneDriveControllerSessionUpdated @"VLCOneDriveControllerSessionUpdated"

@class VLCOneDriveItem;

/// The media found in a OneDrive folder and all of its subfolders.
@interface VLCOneDriveFolderScan : NSObject

/// Files which are neither on the device nor waiting to be downloaded.
@property (nonatomic, readonly) NSUInteger numberOfNewFiles;
@property (nonatomic, readonly) int64_t sizeOfNewFiles;
@property (nonatomic, readonly) NSUInteger numberOfExistingFiles;

@end

@interface VLCOneDriveController : VLCCloudStorageController

/// nil for the root folder
@property (nonatomic, readonly) VLCOneDriveItem *currentFolder;
@property (nonatomic) UIViewController *presentingViewController;

+ (VLCOneDriveController *)sharedInstance;

- (void)loginWithViewController:(UIViewController*)presentingViewController;

/// Continues the downloads of the last launch. To be called when the app launches.
- (void)restoreDownloads;
/// Returns NO if the session doesn't belong to OneDrive.
- (BOOL)handleEventsForBackgroundURLSession:(NSString *)identifier completionHandler:(void (^)(void))completionHandler;

- (void)startDownloadingODItem:(VLCOneDriveItem *)item;

/// Looks for media in the folder and all of its subfolders. The completion handler is called on
/// the main thread, unless the returned progress was cancelled before.
- (NSProgress *)scanFolder:(VLCOneDriveItem *)folder
         completionHandler:(void (^)(VLCOneDriveFolderScan *scan, NSError *error))completionHandler;
/// Downloads the new files of the scan, recreating the OneDrive folder structure on the device.
- (void)downloadFilesOfScan:(VLCOneDriveFolderScan *)scan;
/// The free space left on the device once all the waiting downloads are done.
- (int64_t)availableCapacity;

/// Whether there is a file with the same name and size on the device. Always NO for folders.
- (BOOL)isItemDownloaded:(VLCOneDriveItem *)item;
/// Removes the file from the device, but not from OneDrive.
- (BOOL)removeDownloadOfItem:(VLCOneDriveItem *)item error:(NSError **)error;

- (NSString *)configureSubtitleWithFileName:(NSString *)fileName folderItems:(NSArray *)folderItems;

/// Opens the folder and loads its items.
- (void)openFolder:(VLCOneDriveItem *)folder;
/// Goes back to the parent folder and loads its items. Returns NO for the root folder.
- (BOOL)leaveFolder;

@end
