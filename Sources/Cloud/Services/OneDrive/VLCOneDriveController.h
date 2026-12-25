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

/// Posted when files or folders might have to be shown as downloaded, or not anymore.
#define VLCOneDriveControllerDownloadedItemsUpdated @"VLCOneDriveControllerDownloadedItemsUpdated"

@class VLCOneDriveItem;
@class VLCOneDriveFolderScan;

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

/// Whether the file is on the device. For a folder, whether all the media in it and in its subfolders is.
- (BOOL)isItemDownloaded:(VLCOneDriveItem *)item;
/// Checks again which folders of the current folder are downloaded.
- (void)checkDownloadedFolders;
/// Prefers the file on the device over streaming it.
- (NSURL *)playbackURLOfItem:(VLCOneDriveItem *)item;
/// Removes the file from the device, but not from OneDrive.
- (BOOL)removeDownloadOfItem:(VLCOneDriveItem *)item error:(NSError **)error;
/// Removes the downloaded files of the scan from the device, but not from OneDrive.
- (BOOL)removeDownloadsOfScan:(VLCOneDriveFolderScan *)scan error:(NSError **)error;

- (NSString *)configureSubtitleWithFileName:(NSString *)fileName folderItems:(NSArray *)folderItems;

/// Opens the folder and loads its items.
- (void)openFolder:(VLCOneDriveItem *)folder;
/// Goes back to the parent folder and loads its items. Returns NO for the root folder.
- (BOOL)leaveFolder;

@end
