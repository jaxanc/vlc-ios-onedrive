/*****************************************************************************
 * OneDriveLocalFiles.swift
 * VLC for iOS
 *****************************************************************************
 * Copyright (c) 2026 VideoLAN. All rights reserved.
 *
 * Refer to the COPYING file of the official project for license.
 *****************************************************************************/

import Foundation

/// Finds the files on the device which were downloaded from OneDrive.
@objc(VLCOneDriveLocalFiles)
final class OneDriveLocalFiles: NSObject {
    /// Names tried for a file, as downloads are renamed to not replace another file
    private static let maximumNumberOfNames = 10

    private let documentsPath: String
    private let fileManager = FileManager.default

    @objc init(documentsPath: String) {
        self.documentsPath = documentsPath
        super.init()
    }

    // MARK: - Folders

    /// Mirrors the location in OneDrive, so that a folder ends up in the same place on the device
    /// regardless of whether it was downloaded on its own or as a part of its parent folder.
    func directoryPath(forFolder folder: OneDriveItem) -> String {
        return Self.path(byAppending: folder.name, to: parentDirectoryPath(of: folder))
    }

    private func parentDirectoryPath(of item: OneDriveItem) -> String {
        // Percent-encoded and looks like "/drive/root:/Videos/Some%20Show"
        guard let parentPath = item.parentPath, let root = parentPath.range(of: "root:") else {
            return documentsPath
        }
        return parentPath[root.upperBound...].components(separatedBy: "/").reduce(documentsPath) {
            Self.path(byAppending: $1.removingPercentEncoding ?? $1, to: $0)
        }
    }

    static func path(byAppending name: String, to path: String) -> String {
        // Never leave the documents folder, whatever the server sends
        let name = name.replacingOccurrences(of: "/", with: "_")
        return ["", ".", ".."].contains(name) ? path : path + "/" + name
    }

    /// Whether it is worth asking the server for the content of a folder.
    func mightContainDownloads(ofFolder folder: OneDriveItem) -> Bool {
        if fileManager.fileExists(atPath: directoryPath(forFolder: folder)) {
            return true
        }
        // Files which were downloaded on their own
        let names = (try? fileManager.contentsOfDirectory(atPath: documentsPath)) ?? []
        return names.contains { name in
            var isDirectory: ObjCBool = false
            return !name.hasPrefix(".")
                && fileManager.fileExists(atPath: documentsPath + "/" + name, isDirectory: &isDirectory)
                && !isDirectory.boolValue
        }
    }

    // MARK: - Files

    /// A file is in the documents folder if it was downloaded on its own, or else in the same folder as in OneDrive.
    func paths(of file: OneDriveItem, directoryPath: String? = nil) -> [String] {
        guard !file.isFolder else {
            return []
        }
        let directoryPath = directoryPath ?? parentDirectoryPath(of: file)
        let directories = directoryPath == documentsPath ? [documentsPath] : [directoryPath, documentsPath]
        return directories.flatMap { paths(of: file, in: $0) }
    }

    /// Also finds files which were renamed to not replace another one, as "Movie_1.mkv" for example.
    private func paths(of file: OneDriveItem, in directory: String) -> [String] {
        let path = Self.path(byAppending: file.name, to: directory) as NSString
        let pathExtension = path.pathExtension.isEmpty ? "" : "." + path.pathExtension
        let candidates = [path as String] + (1..<Self.maximumNumberOfNames).map {
            path.deletingPathExtension + "_\($0)" + pathExtension
        }
        return candidates.filter {
            let attributes = try? fileManager.attributesOfItem(atPath: $0)
            return attributes?[.type] as? FileAttributeType == .typeRegular
                && (attributes?[.size] as? NSNumber)?.int64Value == file.size
        }
    }

    /// Whether there is a file with the same name and size on the device. Always false for folders.
    @objc(isFileDownloaded:)
    func isDownloaded(_ file: OneDriveItem) -> Bool {
        return !paths(of: file).isEmpty
    }

    /// Prefers the file on the device over streaming it.
    @objc(playbackURLOfFile:)
    func playbackURL(of file: OneDriveItem) -> URL? {
        return paths(of: file).first.map { URL(fileURLWithPath: $0) } ?? file.downloadURL
    }

    /// Removes a file from the device, but not from OneDrive.
    @objc(removeDownloadsOfFile:error:)
    func removeDownloads(of file: OneDriveItem) throws {
        try removeFiles(atPaths: paths(of: file))
    }

    /// Goes on with the other files if one can't be removed.
    func removeFiles(atPaths paths: [String]) throws {
        var failure: Error?
        for path in paths {
            do {
                try fileManager.removeItem(atPath: path)
                removeEmptyDirectories(from: (path as NSString).deletingLastPathComponent)
            } catch {
                failure = failure ?? error
            }
        }
        if let failure = failure {
            throw failure
        }
    }

    private func removeEmptyDirectories(from path: String) {
        var path = path
        // Fails if the directory isn't empty
        while path.hasPrefix(documentsPath + "/"), rmdir(path) == 0 {
            path = (path as NSString).deletingLastPathComponent
        }
    }
}
