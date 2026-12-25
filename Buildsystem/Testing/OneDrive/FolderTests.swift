import Foundation

@MainActor
private final class FakeLister: OneDriveFolderLister {
    var folders = [String: String]()
    var requests = [String]()
    var isOffline = false

    func children(ofItemWithID itemID: String?) async throws -> [OneDriveItem] {
        requests.append(itemID ?? "root")
        await Task.yield()
        guard !isOffline, let json = folders[itemID ?? "root"] else {
            throw URLError(.notConnectedToInternet)
        }
        return try JSONDecoder().decode([OneDriveItem].self, from: Data(json.utf8))
    }
}

/// Tests which files and folders count as downloaded, folder downloads and removing files.
@MainActor
func runFolderTests() async throws {
    let fileManager = FileManager.default
    let documents = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    try fileManager.createDirectory(atPath: documents, withIntermediateDirectories: true)

    func file(_ id: String, _ name: String, size: Int = 5, parent: String = "") -> String {
        return #"{"id":"\#(id)","name":"\#(name)","size":\#(size),"parentReference":{"path":"/drive/root:\#(parent)"},"#
            + #""@microsoft.graph.downloadUrl":"https://d.example/\#(id)"}"#
    }
    func folder(_ id: String, _ name: String, size: Int = 100, parent: String = "") -> String {
        return #"{"id":"\#(id)","name":"\#(name)","size":\#(size),"folder":{},"parentReference":{"path":"/drive/root:\#(parent)"}}"#
    }
    func item(_ json: String) throws -> OneDriveItem {
        return try JSONDecoder().decode(OneDriveItem.self, from: Data(json.utf8))
    }
    func write(_ path: String, size: Int = 5) throws {
        let path = documents + "/" + path
        try fileManager.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(count: size).write(to: URL(fileURLWithPath: path))
    }
    func exists(_ path: String) -> Bool {
        return fileManager.fileExists(atPath: documents + "/" + path)
    }

    // Single files
    let local = OneDriveLocalFiles(documentsPath: documents)
    let movie = try item(file("m", "Movie.mkv", parent: "/TV%20%26%20Film"))
    check(!local.isDownloaded(movie), "missing file")
    check(local.playbackURL(of: movie)?.absoluteString == "https://d.example/m", "missing file is streamed")
    try write("Movie.mkv", size: 4)
    check(!local.isDownloaded(movie), "file with another size")
    try write("Movie_1.mkv")
    check(local.isDownloaded(movie), "renamed file in the documents folder")
    try write("TV & Film/Movie.mkv")
    check(local.playbackURL(of: movie)?.path == documents + "/TV & Film/Movie.mkv", "downloaded file is played from the device")
    try local.removeDownloads(of: movie)
    check(!local.isDownloaded(movie) && !exists("Movie_1.mkv") && !exists("TV & Film"), "file and its empty folder are removed")
    check(exists("Movie.mkv") && fileManager.fileExists(atPath: documents), "other files stay")
    try fileManager.removeItem(atPath: documents + "/Movie.mkv")
    let evil = try item(file("x", "../../x.mkv", parent: "/../.."))
    let evilFolder = try item(folder("y", "..", parent: "/.."))
    check(local.paths(of: evil).isEmpty && local.directoryPath(forFolder: evilFolder) == documents,
          "paths stay in the documents folder")

    // A show with two seasons, extras without media, and a folder without anything
    let lister = FakeLister()
    lister.folders = [
        "show": "[" + [folder("s2", "Season 2", parent: "/Show"), folder("s1", "Season 1", parent: "/Show"),
                       folder("art", "Art", parent: "/Show"), file("n", "notes.txt", parent: "/Show")].joined(separator: ",") + "]",
        "s1": "[" + [file("e10", "E10.mkv", parent: "/Show/Season%201"), file("e2", "E2.mkv", parent: "/Show/Season%201")].joined(separator: ",") + "]",
        "s2": "[" + file("f1", "F1.mkv", parent: "/Show/Season%202") + "]",
        "art": "[" + file("p", "poster.jpg", parent: "/Show/Art") + "]",
        "empty": "[]"
    ]
    var queued = Set<String>()
    func makeScanner() -> OneDriveFolderScanner {
        return OneDriveFolderScanner(lister: lister, localFiles: local, isSupported: { $0.hasSuffix(".mkv") }, isQueued: { queued.contains($0) })
    }
    var scanner = makeScanner()
    let show = try item(folder("show", "Show"))
    let season1 = try item(folder("s1", "Season 1", parent: "/Show"))
    let season2 = try item(folder("s2", "Season 2", parent: "/Show"))
    let empty = try item(folder("empty", "Empty", size: 0))
    let all = [show, season1, season2, empty]
    func status(_ folders: [OneDriveItem]) async throws -> [Bool] {
        scanner.check(folders)
        try await Task.sleep(nanoseconds: 50_000_000)
        return folders.map { scanner.isDownloaded($0) }
    }

    check(try await status(all) == [false, false, false, false], "nothing is downloaded")
    check(lister.requests.isEmpty, "no requests without any local file")

    // Folder download
    queued = ["f1"]
    var scan = try await scanner.scan(show, reload: true)
    check(scan.newFiles.map { $0.item.itemID } == ["e2", "e10"], "natural order, media only")
    check(scan.newFiles.allSatisfy { $0.directoryPath == documents + "/Show/Season 1" }, "folder structure is kept")
    check(scan.sizeOfNewFiles == 10 && scan.numberOfExistingFiles == 1 && scan.numberOfDownloadedFiles == 0, "waiting files are skipped")
    queued = []

    // Ticks from the bottom to the top
    var changes = 0
    scanner = makeScanner()
    scanner.changeHandler = { changes += 1 }
    try write("Show/Season 1/E2.mkv")
    check(try await status(all) == [false, false, false, false] && changes == 0, "incomplete season")
    try write("Show/Season 1/E10.mkv")
    check(try await status(all) == [false, true, false, false] && changes == 1, "one season")
    lister.requests = []
    try write("Show/Season 2/F1.mkv")
    check(try await status(all) == [true, true, true, false] && changes == 3, "all seasons complete the show")
    check(lister.requests.allSatisfy { ["s2", "art"].contains($0) }, "known folders aren't loaded again")

    // Changes in OneDrive
    lister.folders["s2"] = "[" + [file("f1", "F1.mkv", parent: "/Show/Season%202"), file("f2", "F2.mkv", parent: "/Show/Season%202")].joined(separator: ",") + "]"
    let changedSeason2 = try item(folder("s2", "Season 2", size: 200, parent: "/Show"))
    check(try await status([changedSeason2]) == [false], "new file in OneDrive")
    scan = try await scanner.scan(show, reload: true)
    check(scan.newFiles.map { $0.item.itemID } == ["f2"] && scan.numberOfDownloadedFiles == 3, "only the new file is downloaded")
    // Downloaded on its own instead of with the folder
    try write("F2.mkv")
    check(try await status([show, season2]) == [true, true], "file in the documents folder counts")

    // Without a connection
    scanner.forgetListings()
    lister.isOffline = true
    check(try await status([show]) == [true], "offline keeps the tick")
    var error: Error?
    do { _ = try await scanner.scan(show, reload: true) } catch let failure { error = failure }
    check(error is URLError, "failed scan")
    lister.isOffline = false

    // Cancelling
    var isCompleted = false
    let progress = scanner.scan(show, reload: true) { _, _ in isCompleted = true }
    progress.cancel()
    try await Task.sleep(nanoseconds: 50_000_000)
    check(!isCompleted, "cancelled scan")

    // Navigating while folders are checked
    scanner = makeScanner()
    scanner.check(all)
    check(try await status([season1]) == [true], "folders of the last call are checked")

    // Removing
    check(try await status(all) == [true, true, true, false], "before removing")
    scan = try await scanner.scan(season1, reload: false)
    check(scan.numberOfDownloadedFiles == 2 && scan.sizeOfDownloadedFiles == 10, "files to remove")
    try scanner.removeDownloads(of: scan)
    check(!exists("Show/Season 1") && exists("Show/Season 2/F1.mkv") && exists("F2.mkv"), "only the season is removed")
    check(try await status(all) == [false, false, true, false], "ticks after removing")
    scanner.reset()
    check(!scanner.isDownloaded(season2), "reset")

    try fileManager.removeItem(atPath: documents)
}
