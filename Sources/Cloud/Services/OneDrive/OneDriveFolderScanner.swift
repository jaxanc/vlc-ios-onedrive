/*****************************************************************************
 * OneDriveFolderScanner.swift
 * VLC for iOS
 *****************************************************************************
 * Copyright (c) 2026 VideoLAN. All rights reserved.
 *
 * Refer to the COPYING file of the official project for license.
 *****************************************************************************/

import Foundation

@MainActor
protocol OneDriveFolderLister: AnyObject {
    func children(ofItemWithID itemID: String?) async throws -> [OneDriveItem]
}

extension OneDriveClient: OneDriveFolderLister {}

/// The media found in a OneDrive folder and all of its subfolders.
@objc(VLCOneDriveFolderScan)
final class OneDriveFolderScan: NSObject {
    /// Neither on the device nor waiting to be downloaded
    fileprivate(set) var newFiles = [(item: OneDriveItem, directoryPath: String)]()
    fileprivate(set) var downloadedFiles = [(item: OneDriveItem, paths: [String])]()
    fileprivate(set) var numberOfQueuedFiles = 0

    @objc var numberOfNewFiles: Int {
        return newFiles.count
    }

    @objc var sizeOfNewFiles: Int64 {
        return newFiles.reduce(0) { $0 + $1.item.size }
    }

    /// On the device or waiting to be downloaded
    @objc var numberOfExistingFiles: Int {
        return downloadedFiles.count + numberOfQueuedFiles
    }

    @objc var numberOfDownloadedFiles: Int {
        return downloadedFiles.count
    }

    /// The space used on the device
    @objc var sizeOfDownloadedFiles: Int64 {
        return downloadedFiles.reduce(0) { $0 + $1.item.size * Int64($1.paths.count) }
    }
}

/// Looks into folders and all of their subfolders, to download them and to tell whether they are downloaded.
@objc(VLCOneDriveFolderScanner)
@MainActor
final class OneDriveFolderScanner: NSObject {
    private struct Listing {
        let size: Int64
        let children: [OneDriveItem]
    }

    private let lister: OneDriveFolderLister
    private let localFiles: OneDriveLocalFiles
    private let isSupported: (String) -> Bool
    private let isQueued: (String) -> Bool

    private var listings = [String: Listing]()
    private var downloadedFolderIDs = Set<String>()
    private var foldersToCheck = [OneDriveItem]()
    private var isChecking = false
    private var needsCheck = false

    /// Called when the result of `isFolderDownloaded(_:)` changed for any folder.
    @objc var changeHandler: (() -> Void)?

    init(lister: OneDriveFolderLister, localFiles: OneDriveLocalFiles,
         isSupported: @escaping (String) -> Bool, isQueued: @escaping (String) -> Bool) {
        self.lister = lister
        self.localFiles = localFiles
        self.isSupported = isSupported
        self.isQueued = isQueued
        super.init()
    }

    /// The handlers get the name and the item ID of a file.
    @objc convenience init(client: OneDriveClient, localFiles: OneDriveLocalFiles,
                           isSupported: @escaping (String) -> Bool, isQueued: @escaping (String) -> Bool) {
        self.init(lister: client, localFiles: localFiles, isSupported: isSupported, isQueued: isQueued)
    }

    // MARK: - Scan

    /// Uses the known content of the folders unless it is asked to reload it. The completion handler
    /// is called on the main thread, unless the returned progress was cancelled before.
    @objc(scanFolder:reload:completionHandler:)
    func scan(_ folder: OneDriveItem, reload: Bool,
              completionHandler: @escaping (OneDriveFolderScan?, Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: -1)
        Task {
            do {
                let scan = try await self.scan(folder, reload: reload, progress: progress)
                if !progress.isCancelled {
                    completionHandler(scan, nil)
                }
            } catch {
                if !progress.isCancelled {
                    completionHandler(nil, error)
                }
            }
        }
        return progress
    }

    func scan(_ folder: OneDriveItem, reload: Bool, progress: Progress? = nil) async throws -> OneDriveFolderScan {
        let scan = OneDriveFolderScan()
        var folders = [(item: folder, directoryPath: localFiles.directoryPath(forFolder: folder))]

        while !folders.isEmpty {
            if progress?.isCancelled == true {
                throw CancellationError()
            }
            let current = folders.removeFirst()
            let children = try await children(of: current.item, reload: reload).sorted {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            for file in children where !file.isFolder && isSupported(file.name) {
                let paths = localFiles.paths(of: file, directoryPath: current.directoryPath)
                if !paths.isEmpty {
                    scan.downloadedFiles.append((file, paths))
                } else if isQueued(file.itemID) {
                    scan.numberOfQueuedFiles += 1
                } else {
                    scan.newFiles.append((file, current.directoryPath))
                }
            }
            // Depth first, to download one season after the other
            folders.insert(contentsOf: children.filter { $0.isFolder }.map {
                ($0, OneDriveLocalFiles.path(byAppending: $0.name, to: current.directoryPath))
            }, at: 0)
        }
        return scan
    }

    private func children(of folder: OneDriveItem, reload: Bool = false) async throws -> [OneDriveItem] {
        // The size of a folder includes all of its content
        if !reload, let listing = listings[folder.itemID], listing.size == folder.size {
            return listing.children
        }
        let children = try await lister.children(ofItemWithID: folder.itemID)
        listings[folder.itemID] = Listing(size: folder.size, children: children)
        return children
    }

    @objc(downloadFilesOfScan:withDownloader:)
    func download(_ scan: OneDriveFolderScan, with downloader: OneDriveDownloader) {
        for file in scan.newFiles {
            downloader.add(file.item, directoryPath: file.directoryPath)
        }
    }

    /// Removes the files from the device, but not from OneDrive.
    @objc(removeDownloadsOfScan:error:)
    func removeDownloads(of scan: OneDriveFolderScan) throws {
        try localFiles.removeFiles(atPaths: scan.downloadedFiles.flatMap { $0.paths })
    }

    // MARK: - Downloaded folders

    /// Whether all the media in the folder and its subfolders is on the device, as of the last check.
    @objc(isFolderDownloaded:)
    func isDownloaded(_ folder: OneDriveItem) -> Bool {
        return downloadedFolderIDs.contains(folder.itemID)
    }

    /// Checks the folders one after the other, instead of the ones of the last call.
    @objc(checkFolders:)
    func check(_ folders: [OneDriveItem]) {
        foldersToCheck = folders
        needsCheck = true
        guard !isChecking else {
            return
        }
        isChecking = true

        Task {
            while needsCheck {
                needsCheck = false
                for folder in foldersToCheck {
                    // Keep the last result if the server can't be reached
                    if let result = try? await checkDownloaded(folder), !needsCheck {
                        update(folder, isDownloaded: result)
                    }
                    if needsCheck {
                        break
                    }
                }
            }
            isChecking = false
        }
    }

    /// Forgets everything, as another account might be used next.
    @objc func reset() {
        listings = [:]
        downloadedFolderIDs = []
        check([])
    }

    /// Forgets the content of the folders, but not whether they are downloaded.
    @objc func forgetListings() {
        listings = [:]
    }

    private func update(_ folder: OneDriveItem, isDownloaded: Bool) {
        guard isDownloaded != downloadedFolderIDs.contains(folder.itemID) else {
            return
        }
        if isDownloaded {
            downloadedFolderIDs.insert(folder.itemID)
        } else {
            downloadedFolderIDs.remove(folder.itemID)
        }
        changeHandler?()
    }

    private func checkDownloaded(_ folder: OneDriveItem) async throws -> Bool {
        guard localFiles.mightContainDownloads(ofFolder: folder) else {
            return false
        }

        var hasMedia = false
        var folders = [(item: folder, directoryPath: localFiles.directoryPath(forFolder: folder))]
        while !folders.isEmpty {
            let current = folders.removeFirst()
            let children = try await children(of: current.item)

            // Stop at the first missing file, to not load the content of all the folders
            for file in children where !file.isFolder && isSupported(file.name) {
                guard !localFiles.paths(of: file, directoryPath: current.directoryPath).isEmpty else {
                    return false
                }
                hasMedia = true
            }
            folders.insert(contentsOf: children.filter { $0.isFolder }.map {
                ($0, OneDriveLocalFiles.path(byAppending: $0.name, to: current.directoryPath))
            }, at: 0)
        }
        return hasMedia
    }
}
