/*****************************************************************************
 * OneDriveDownloader.swift
 * VLC for iOS
 *****************************************************************************
 * Copyright (c) 2026 VideoLAN. All rights reserved.
 *
 * Refer to the COPYING file of the official project for license.
 *****************************************************************************/

import Foundation

/// Always called on the main thread.
@objc(VLCOneDriveDownloaderDelegate)
@MainActor
protocol OneDriveDownloaderDelegate: AnyObject {
    /// Also called for the downloads which are still there from the last launch.
    func downloadAdded(itemID: String, name: String)
    func downloadProgressed(itemID: String, receivedBytes: Int64, expectedBytes: Int64)
    func downloadFinished(itemID: String, filePath: String)
    func downloadFailed(itemID: String, error: Error)
    func downloadCancelled(itemID: String)
    func downloadsPaused(error: Error)
}

/// Downloads files one after the other, also while the app is suspended or was terminated by the system.
///
/// iOS transfers the files on its own, but it can't get the short-lived download URLs from OneDrive. This
/// requires the app, which iOS only wakes up once in a while, and less often every time. Therefore, a lot of
/// files are handed over at once when the app leaves the foreground.
@objc(VLCOneDriveDownloader)
@MainActor
final class OneDriveDownloader: NSObject {
    @objc static let sessionIdentifier = "org.videolan.vlc.onedrive.downloads"

    private static let foregroundLimit = 3
    private static let backgroundLimit = 20
    private static let maximumAttempts = 3
    /// An older download URL may simply have expired while the file was waiting for its turn.
    private static let minimumURLLifetime: TimeInterval = 5 * 60
    private static let retryDelay: UInt64 = 30 * 1_000_000_000

    private final class Download: Codable {
        let itemID: String
        let name: String
        /// Relative, as the path of the documents folder changes with app updates
        let directory: String
        var size: Int64
        var failedAttempts = 0
        var urlDate: Date?

        // Not saved
        var taskIdentifier: Int?
        var receivedBytes: Int64 = 0
        var resumeData: Data?

        enum CodingKeys: String, CodingKey {
            case itemID, name, directory, size, failedAttempts, urlDate
        }

        init(itemID: String, name: String, directory: String, size: Int64) {
            self.itemID = itemID
            self.name = name
            self.directory = directory
            self.size = size
        }
    }

    @objc weak var delegate: OneDriveDownloaderDelegate?
    /// More files are handed over to the system in the background.
    @objc var isInBackground = false

    private let client: OneDriveClient
    private let documentsPath: String
    private let storeURL: URL
    private let configuration: URLSessionConfiguration
    private lazy var session = URLSession(configuration: configuration, delegate: self, delegateQueue: .main)

    private var downloads = [Download]()
    private var isStarted = false
    private var isRestored = false
    private var fillTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var backgroundEventsCompletionHandler: (() -> Void)?

    init(client: OneDriveClient, documentsPath: String, storeURL: URL, configuration: URLSessionConfiguration) {
        self.client = client
        self.documentsPath = documentsPath
        self.storeURL = storeURL
        self.configuration = configuration
        super.init()
    }

    @objc convenience init(client: OneDriveClient, documentsPath: String) {
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        configuration.httpMaximumConnectionsPerHost = Self.foregroundLimit
        let supportURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.init(client: client,
                  documentsPath: documentsPath,
                  storeURL: supportURL.appendingPathComponent("OneDriveDownloads.json"),
                  configuration: configuration)
    }

    // MARK: - Queue

    /// The space which is still needed for the queue.
    @objc var remainingSize: Int64 {
        return downloads.reduce(0) { $0 + max($1.size - $1.receivedBytes, 0) }
    }

    @objc(containsItemWithID:)
    func contains(itemID: String) -> Bool {
        return download(itemID) != nil
    }

    /// Restores the queue of the last launch. To be called as soon as the app launches, also in the background.
    @objc func start() {
        guard !isStarted else {
            return
        }
        isStarted = true

        if let data = try? Data(contentsOf: storeURL) {
            downloads = (try? JSONDecoder().decode([Download].self, from: data)) ?? []
        }
        for download in downloads {
            delegate?.downloadAdded(itemID: download.itemID, name: download.name)
        }

        session.getAllTasks { tasks in
            Task { @MainActor in
                self.adopt(tasks)
            }
        }
    }

    @objc(addItem:directoryPath:)
    func add(_ item: OneDriveItem, directoryPath: String) {
        guard !item.isFolder, !contains(itemID: item.itemID) else {
            return
        }
        start()
        let directory = directoryPath.hasPrefix(documentsPath) ? String(directoryPath.dropFirst(documentsPath.count)) : ""
        downloads.append(Download(itemID: item.itemID, name: item.name, directory: directory, size: item.size))
        delegate?.downloadAdded(itemID: item.itemID, name: item.name)
        save()
        // Once all the files of a folder were added
        Task { fill() }
    }

    @objc(cancelItemWithID:)
    func cancel(itemID: String) {
        guard let download = download(itemID) else {
            return
        }
        remove(download)
        delegate?.downloadCancelled(itemID: itemID)
        fill()
    }

    @objc func cancelAll() {
        let itemIDs = downloads.map { $0.itemID }
        itemIDs.compactMap(download).forEach(remove)
        itemIDs.forEach { delegate?.downloadCancelled(itemID: $0) }
    }

    /// Hands over as many files as possible to the system.
    @objc func fill() {
        guard isRestored, fillTask == nil, client.isSignedIn, nextDownload != nil else {
            return
        }
        retryTask?.cancel()
        retryTask = nil
        fillTask = Task {
            while !Task.isCancelled, let download = nextDownload {
                guard await startDownload(download) else {
                    break
                }
            }
            fillTask = nil
        }
    }

    /// Calls the completion handler once the files were handed over, to know when the app may be suspended.
    @objc(fillWithCompletionHandler:)
    func fill(completionHandler: @escaping () -> Void) {
        fill()
        let task = fillTask
        Task {
            await task?.value
            completionHandler()
        }
    }

    /// The completion handler of -application:handleEventsForBackgroundURLSession:completionHandler:
    @objc(handleBackgroundEventsWithCompletionHandler:)
    func handleBackgroundEvents(completionHandler: @escaping () -> Void) {
        backgroundEventsCompletionHandler = completionHandler
        start()
    }

    // MARK: - Tasks

    private var nextDownload: Download? {
        let limit = isInBackground ? Self.backgroundLimit : Self.foregroundLimit
        guard downloads.filter({ $0.taskIdentifier != nil }).count < limit else {
            return nil
        }
        return downloads.first { $0.taskIdentifier == nil }
    }

    private func download(_ itemID: String?) -> Download? {
        return downloads.first { $0.itemID == itemID }
    }

    private func adopt(_ tasks: [URLSessionTask]) {
        for task in tasks {
            if let download = download(task.taskDescription), download.taskIdentifier == nil {
                download.taskIdentifier = task.taskIdentifier
                download.receivedBytes = task.countOfBytesReceived
            } else if task.taskIdentifier != download(task.taskDescription)?.taskIdentifier {
                task.cancel()
            }
        }
        isRestored = true
        fill()
    }

    /// Returns NO if there is no point in trying the next file.
    private func startDownload(_ download: Download) async -> Bool {
        let task: URLSessionDownloadTask
        if let resumeData = download.resumeData {
            download.resumeData = nil
            task = session.downloadTask(withResumeData: resumeData)
        } else {
            do {
                let (request, size) = try await client.downloadRequest(forItemWithID: download.itemID)
                // Cancelled or finished in the meantime
                guard downloads.contains(where: { $0 === download }), download.taskIdentifier == nil else {
                    return true
                }
                download.size = size
                download.urlDate = Date()
                task = session.downloadTask(with: request)
            } catch {
                return handleRequestError(error, of: download)
            }
        }
        task.taskDescription = download.itemID
        download.taskIdentifier = task.taskIdentifier
        download.receivedBytes = 0
        save()
        task.resume()
        return true
    }

    private func handleRequestError(_ error: Error, of download: Download) -> Bool {
        // Cancelled in the meantime
        guard downloads.contains(where: { $0 === download }) else {
            return true
        }
        if case OneDriveError.signInRequired = error {
            delegate?.downloadsPaused(error: error)
            return false
        }
        if case OneDriveError.server(let status, _) = error, status < 500, status != 429 {
            // Most likely, the file was deleted
            fail(download, error: error)
            return true
        }
        // Offline, or a problem of the server
        retryTask = Task {
            try? await Task.sleep(nanoseconds: Self.retryDelay)
            if !Task.isCancelled {
                fill()
            }
        }
        return false
    }

    private func retry(_ download: Download, error: Error, countsAsFailure: Bool) {
        download.taskIdentifier = nil
        download.receivedBytes = 0
        if countsAsFailure {
            download.failedAttempts += 1
        }
        if download.failedAttempts >= Self.maximumAttempts {
            fail(download, error: error)
        } else {
            save()
        }
        fill()
    }

    private func fail(_ download: Download, error: Error) {
        remove(download)
        delegate?.downloadFailed(itemID: download.itemID, error: error)
    }

    private func remove(_ download: Download) {
        downloads.removeAll { $0 === download }
        save()
        guard download.taskIdentifier != nil else {
            return
        }
        session.getAllTasks { tasks in
            tasks.filter { $0.taskDescription == download.itemID && $0.taskIdentifier == download.taskIdentifier }
                .forEach { $0.cancel() }
        }
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(downloads).write(to: storeURL, options: .atomic)
        } catch {
            NSLog("OneDrive: failed to save the download queue (%@)", error.localizedDescription)
        }
    }

    // MARK: - Files

    private func store(_ location: URL, of download: Download) throws -> String {
        let directoryURL = URL(fileURLWithPath: documentsPath + download.directory, isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        // Never leave the folder, whatever the server sends
        var name = download.name.replacingOccurrences(of: "/", with: "_")
        if ["", ".", ".."].contains(name) {
            name = "_"
        }
        let baseName = (name as NSString).deletingPathExtension
        let pathExtension = (name as NSString).pathExtension
        var destination = directoryURL.appendingPathComponent(name)
        var count = 1
        while FileManager.default.fileExists(atPath: destination.path) {
            let newName = "\(baseName)_\(count)" + (pathExtension.isEmpty ? "" : "." + pathExtension)
            destination = directoryURL.appendingPathComponent(newName)
            count += 1
        }
        try FileManager.default.moveItem(at: location, to: destination)
        return destination.path
    }

    // MARK: - Task events

    private func taskFinished(itemID: String?, response: URLResponse?, location: URL) {
        // The file might come from a task of the last launch which wasn't reported in time to be adopted
        guard let download = download(itemID) else {
            return
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 || status == 206 else {
            let age = -(download.urlDate ?? Date()).timeIntervalSinceNow
            retry(download,
                  error: OneDriveError.server(status: status, message: nil),
                  countsAsFailure: age < Self.minimumURLLifetime)
            return
        }

        do {
            let path = try store(location, of: download)
            remove(download)
            delegate?.downloadFinished(itemID: download.itemID, filePath: path)
        } catch {
            fail(download, error: error)
        }
        fill()
    }

    private func taskFailed(itemID: String?, taskIdentifier: Int, error: Error) {
        guard let download = download(itemID),
              download.taskIdentifier == nil || download.taskIdentifier == taskIdentifier else {
            return
        }
        let userInfo = (error as NSError).userInfo
        download.resumeData = userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        // The user closed the app in the app switcher, or the system stopped the download
        let isInterruption = userInfo[NSURLErrorBackgroundTaskCancelledReasonKey] != nil
        retry(download, error: error, countsAsFailure: !isInterruption)
    }

    private func backgroundEventsFinished() {
        // iOS suspends the app again as soon as the completion handler is called
        fill { [weak self] in
            self?.backgroundEventsCompletionHandler?()
            self?.backgroundEventsCompletionHandler = nil
        }
    }
}

// The delegate queue of the session is the main queue
extension OneDriveDownloader: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                                totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        MainActor.assumeIsolated {
            guard let download = download(downloadTask.taskDescription),
                  download.taskIdentifier == downloadTask.taskIdentifier else {
                return
            }
            download.receivedBytes = totalBytesWritten
            delegate?.downloadProgressed(itemID: download.itemID, receivedBytes: totalBytesWritten,
                                         expectedBytes: max(totalBytesExpectedToWrite, download.size))
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The file is removed as soon as this method returns
        MainActor.assumeIsolated {
            taskFinished(itemID: downloadTask.taskDescription, response: downloadTask.response, location: location)
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error = error else {
            return
        }
        MainActor.assumeIsolated {
            taskFailed(itemID: task.taskDescription, taskIdentifier: task.taskIdentifier, error: error)
        }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        MainActor.assumeIsolated {
            backgroundEventsFinished()
        }
    }
}
