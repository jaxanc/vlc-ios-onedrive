// Tests the OneDrive login and client against a fake server, without an app or a simulator:
// swiftc Sources/Cloud/Services/OneDrive/*.swift Buildsystem/Testing/OneDrive/*.swift -o build/onedrive && build/onedrive

import Foundation

final class FakeServer: URLProtocol {
    typealias Reply = (status: Int, headers: [String: String], body: String)
    static let lock = NSLock()
    static var handler: (URLRequest, String) -> Reply = { _, _ in (500, [:], "") }
    static var requests = [URLRequest]()

    override class func canInit(with request: URLRequest) -> Bool { return true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { return request }
    /// To be able to have several downloads at the same time
    static var fileDelay = 0.0
    override func stopLoading() {}

    override func startLoading() {
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
                body.append(buffer, count: count)
            }
        }
        Self.lock.lock()
        Self.requests.append(request)
        let reply = Self.handler(request, String(data: body, encoding: .utf8)!)
        Self.lock.unlock()

        let delay = request.url!.host == "d.example" ? Self.fileDelay : 0
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
            if reply.status < 0 {
                // Stopped by the system, instead of a network problem
                let userInfo = [NSURLErrorBackgroundTaskCancelledReasonKey: NSURLErrorCancelledReasonUserForceQuitApplication]
                self.client?.urlProtocol(self, didFailWithError: NSError(domain: NSURLErrorDomain, code: reply.status, userInfo: userInfo))
                return
            }
            let response = HTTPURLResponse(url: self.request.url!, statusCode: reply.status, httpVersion: nil, headerFields: reply.headers)!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    static func reset(_ handler: @escaping (URLRequest, String) -> Reply) {
        lock.lock()
        requests = []
        self.handler = handler
        lock.unlock()
    }
}

final class MemoryStore: OneDriveTokenStore {
    var refreshToken: String?
}

var failures = 0
func check(_ condition: Bool, _ name: String) {
    print(condition ? "ok   \(name)" : "FAIL \(name)")
    failures += condition ? 0 : 1
}

func failure(_ body: () async throws -> Void) async -> Error? {
    do {
        try await body()
        return nil
    } catch {
        return error
    }
}

func isTokenRequest(_ request: URLRequest) -> Bool {
    return request.url!.absoluteString == "https://login.microsoftonline.com/consumers/oauth2/v2.0/token"
}

@MainActor
func makeClient(_ store: MemoryStore) -> OneDriveClient {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FakeServer.self]
    let session = URLSession(configuration: configuration)
    let authenticator = OneDriveAuthenticator(clientID: "client", bundleIdentifier: "com.example.vlc", store: store, urlSession: session)
    return OneDriveClient(authenticator: authenticator, urlSession: session)
}

@MainActor
func runTests() async throws {
    let store = MemoryStore()
    let tokenReply: FakeServer.Reply = (200, [:], #"{"access_token":"A1","refresh_token":"R2","expires_in":3600}"#)

    // Login page, with the example of RFC 7636
    let url = makeClient(store).authenticator.authorizationURL(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", state: "S")
    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.reduce(into: [:]) { $0[$1.name] = $1.value }
    check(query["code_challenge"] == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", "PKCE challenge")
    check(query["redirect_uri"] == "msauth.com.example.vlc://auth", "redirect URI")
    check(query["scope"] == "https://graph.microsoft.com/Files.Read offline_access", "read-only scope")

    // Callback
    let code = try OneDriveAuthenticator.authorizationCode(from: URL(string: "msauth.x://auth?code=M.C1_%2Ba&state=S")!, state: "S")
    check(code == "M.C1_+a", "authorization code")
    check(await failure { _ = try OneDriveAuthenticator.authorizationCode(from: URL(string: "msauth.x://auth?code=C&state=other")!, state: "S") } != nil,
          "wrong state is rejected")
    let denied = await failure { _ = try OneDriveAuthenticator.authorizationCode(from: URL(string: "msauth.x://auth?error=access_denied&state=S")!, state: "S") }
    check((denied as NSError?)?.code == NSUserCancelledError, "denied access counts as cancelled")

    // Not logged in
    check(await failure { _ = try await makeClient(store).children(ofItemWithID: nil) } is OneDriveError, "login required")

    // Concurrent requests share one renewal, and the new refresh token is stored
    store.refreshToken = "R1"
    var tokenBody = ""
    FakeServer.reset { request, body in
        if isTokenRequest(request) {
            tokenBody = body
            return tokenReply
        }
        return (200, [:], #"{"value":[]}"#)
    }
    let client = makeClient(store)
    async let first = client.children(ofItemWithID: nil)
    async let second = client.children(ofItemWithID: "A!1")
    _ = try await (first, second)
    check(FakeServer.requests.filter(isTokenRequest).count == 1, "one renewal")
    check(tokenBody == "client_id=client&grant_type=refresh_token&refresh_token=R1&scope=https%3A%2F%2Fgraph.microsoft.com%2FFiles.Read%20offline_access", "renewal body")
    check(store.refreshToken == "R2", "refresh token is replaced")
    let graphRequests = FakeServer.requests.filter { !isTokenRequest($0) }
    check(graphRequests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer A1" }, "authorization header")
    check(graphRequests.contains { $0.url!.path == "/v1.0/me/drive/items/A!1/children" }, "folder URL")
    check(graphRequests.contains { $0.url!.path == "/v1.0/me/drive/root/children" }, "root URL")

    // Pages and items
    FakeServer.reset { request, _ in
        if request.url!.query!.contains("skiptoken") {
            return (200, [:], #"{"value":[{"id":"3","name":"c.mkv","size":5000000000,"video":{"duration":61000},"file":{}}]}"#)
        }
        return (200, [:], #"""
        {"@odata.nextLink":"https://graph.microsoft.com/v1.0/me/drive/root/children?$skiptoken=x","value":[
        {"id":"1","name":"Shows","size":10,"folder":{"childCount":2},"parentReference":{"driveId":"d","path":"/drive/root:/A%20B"}},
        {"id":"2","name":"b.mp3","audio":{"duration":1000},"thumbnails":[{"id":"0","medium":{"url":"https://t.example/2"}}],
        "@microsoft.graph.downloadUrl":"https://d.example/2"},
        {"id":"4","name":"plain.mkv","video":{},"thumbnails":[]}]}
        """#)
    }
    let items = try await client.children(ofItemWithID: nil)
    check(items.map { $0.itemID } == ["1", "2", "4", "3"], "all pages")
    check(items[0].isFolder && items[0].parentPath == "/drive/root:/A%20B", "folder")
    check(items[1].isAudio && !items[1].isFolder && items[1].downloadURL?.host == "d.example" && items[1].thumbnailURL?.host == "t.example", "audio")
    check(items[3].isVideo && items[3].duration == 61000 && items[3].size == 5_000_000_000, "video")

    // The token is never sent to another server
    FakeServer.reset { _, _ in (200, [:], #"{"@odata.nextLink":"https://evil.example/","value":[]}"#) }
    check(await failure { _ = try await client.children(ofItemWithID: nil) } != nil, "foreign page is rejected")
    check(FakeServer.requests.allSatisfy { $0.url!.host == "graph.microsoft.com" }, "foreign page is not requested")

    // Rejected token and rate limit
    var attempts = 0
    FakeServer.reset { request, _ in
        if isTokenRequest(request) {
            return tokenReply
        }
        attempts += 1
        switch attempts {
        case 1: return (401, [:], "")
        case 2: return (429, ["Retry-After": "0"], "")
        default: return (200, [:], #"{"value":[]}"#)
        }
    }
    _ = try await client.children(ofItemWithID: nil)
    check(attempts == 3 && FakeServer.requests.filter(isTokenRequest).count == 1, "retries")

    // Server errors
    FakeServer.reset { _, _ in (404, [:], #"{"error":{"code":"itemNotFound","message":"Item does not exist"}}"#) }
    check(await failure { _ = try await client.children(ofItemWithID: "x") }?.localizedDescription == "Item does not exist", "error message")

    // Download URLs, with and without a login
    FakeServer.reset { _, _ in (200, [:], #"{"id":"2","size":5,"@microsoft.graph.downloadUrl":"https://d.example/new"}"#) }
    var (request, size) = try await client.downloadRequest(forItemWithID: "2")
    check(request.url?.host == "d.example" && size == 5, "download request")
    check(request.value(forHTTPHeaderField: "Authorization") == nil, "no token for other servers")
    FakeServer.reset { _, _ in (200, [:], #"{"id":"2","@microsoft.graph.downloadUrl":"https://graph.microsoft.com/v1.0/contentStream"}"#) }
    (request, size) = try await client.downloadRequest(forItemWithID: "2")
    check(request.value(forHTTPHeaderField: "Authorization") == "Bearer A1", "authenticated download request")

    // A server problem keeps the login, an expired login doesn't
    FakeServer.reset { _, _ in (503, [:], "") }
    let restarted = makeClient(store)
    check(await failure { _ = try await restarted.children(ofItemWithID: nil) } != nil && restarted.isSignedIn, "login survives a server problem")
    FakeServer.reset { _, _ in (400, [:], #"{"error":"invalid_grant","error_description":"expired"}"#) }
    check(await failure { _ = try await restarted.children(ofItemWithID: nil) } != nil && !restarted.isSignedIn, "expired login")

    store.refreshToken = "R"
    client.signOut()
    check(store.refreshToken == nil && !client.isSignedIn, "logout")
}

// MARK: - Downloads

@MainActor
final class Recorder: OneDriveDownloaderDelegate {
    var events = [String]()
    func downloadAdded(itemID: String, name: String) { events.append("added \(itemID)") }
    func downloadProgressed(itemID: String, receivedBytes: Int64, expectedBytes: Int64) {}
    func downloadFinished(itemID: String, filePath: String) { events.append("finished \(itemID)") }
    func downloadFailed(itemID: String, error: Error) { events.append("failed \(itemID)") }
    func downloadCancelled(itemID: String) { events.append("cancelled \(itemID)") }
    func downloadsPaused(error: Error) { events.append("paused") }

    func count(_ prefix: String) -> Int {
        return events.filter { $0.hasPrefix(prefix) }.count
    }
}

@MainActor
func runDownloadTests() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let documents = folder.appendingPathComponent("Documents").path
    let tokens = MemoryStore()
    tokens.refreshToken = "R"

    func launch() -> (OneDriveDownloader, Recorder) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeServer.self]
        let downloader = OneDriveDownloader(client: makeClient(tokens), documentsPath: documents,
                                            storeURL: folder.appendingPathComponent("queue.json"), configuration: configuration)
        let recorder = Recorder()
        downloader.delegate = recorder
        downloader.start()
        return (downloader, recorder)
    }
    func item(_ id: String, name: String? = nil) throws -> OneDriveItem {
        return try JSONDecoder().decode(OneDriveItem.self, from: Data(#"{"id":"\#(id)","name":"\#(name ?? id + ".mkv")","size":5}"#.utf8))
    }
    func content(_ path: String) -> String? {
        return try? String(contentsOfFile: documents + path, encoding: .utf8)
    }
    func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
    /// Files come from d.example, everything else is answered like OneDrive does
    func serve(_ file: @escaping (String) -> FakeServer.Reply) {
        FakeServer.reset { request, _ in
            if isTokenRequest(request) {
                return (200, [:], #"{"access_token":"A","expires_in":3600}"#)
            }
            let id = request.url!.lastPathComponent
            if request.url!.host == "d.example" {
                return file(id)
            }
            if id == "deleted" {
                return (404, [:], "")
            }
            return (200, [:], #"{"id":"\#(id)","size":5,"@microsoft.graph.downloadUrl":"https://d.example/\#(id)"}"#)
        }
    }
    func numberOfFileRequests(_ id: String) -> Int {
        return FakeServer.requests.filter { $0.url!.host == "d.example" && $0.url!.lastPathComponent == id }.count
    }

    serve { _ in (200, [:], "movie") }
    var (downloader, recorder) = launch()
    for id in ["1", "2", "3", "4", "5"] {
        downloader.add(try item(id), directoryPath: documents + "/Shows/Season 1")
    }
    downloader.add(try item("1"), directoryPath: documents)
    check(downloader.contains(itemID: "5") && downloader.remainingSize == 25, "queue")
    try await wait { recorder.count("finished") == 5 }
    check(recorder.count("added") == 5 && recorder.count("finished") == 5, "all files, without duplicates")
    check(content("/Shows/Season 1/5.mkv") == "movie", "folder structure")
    check(downloader.remainingSize == 0, "queue is empty")

    downloader.add(try item("6", name: "5.mkv"), directoryPath: documents + "/Shows/Season 1")
    downloader.add(try item("7", name: "../../../x.mkv"), directoryPath: documents)
    try await wait { recorder.count("finished") == 7 }
    check(content("/Shows/Season 1/5_1.mkv") == "movie", "existing files are kept")
    check(content("/.._.._.._x.mkv") == "movie", "files stay in the documents folder")

    // Failures don't stop the queue
    var attempts = 0
    serve { id in
        if id == "flaky" {
            attempts += 1
        }
        return id == "bad" || (id == "flaky" && attempts == 1) ? (403, [:], "error page") : (200, [:], "movie")
    }
    recorder.events = []
    for id in ["deleted", "bad", "flaky", "good"] {
        downloader.add(try item(id), directoryPath: documents)
    }
    try await wait { recorder.count("finished") + recorder.count("failed") == 4 }
    check(recorder.count("failed deleted") == 1 && recorder.count("failed bad") == 1, "failures")
    check(numberOfFileRequests("bad") == 3 && content("/bad.mkv") == nil, "limited attempts")
    check(content("/flaky.mkv") == "movie" && content("/good.mkv") == "movie", "other files")

    // An interruption by the system isn't the fault of the file
    var interruptions = 0
    serve { _ in
        interruptions += 1
        return interruptions <= 5 ? (NSURLErrorCancelled, [:], "") : (200, [:], "movie")
    }
    downloader.add(try item("interrupted"), directoryPath: documents)
    try await wait { recorder.count("finished interrupted") == 1 }
    check(content("/interrupted.mkv") == "movie", "interrupted download")

    // Number of files handed over, and cancelling
    FakeServer.fileDelay = 1
    serve { _ in (200, [:], "movie") }
    recorder.events = []
    let ids = (1...25).map { "c\($0)" }
    for id in ids {
        downloader.add(try item(id), directoryPath: documents)
    }
    try await Task.sleep(nanoseconds: 400_000_000)
    let foregroundCount = FakeServer.requests.filter { $0.url!.host != "d.example" }.count
    check(foregroundCount == 3, "foreground limit (\(foregroundCount))")
    downloader.isInBackground = true
    await withCheckedContinuation { continuation in
        downloader.fill { continuation.resume() }
    }
    let backgroundCount = FakeServer.requests.filter { $0.url!.host != "d.example" }.count
    check(backgroundCount == 20, "background limit (\(backgroundCount))")
    downloader.cancel(itemID: "c1")
    check(recorder.events.last == "cancelled c1" && !downloader.contains(itemID: "c1"), "cancel")
    downloader.cancelAll()
    try await Task.sleep(nanoseconds: 1_300_000_000)
    check(recorder.count("cancelled") == 25 && recorder.count("finished") == 0 && recorder.count("failed") == 0, "cancel all")
    check(content("/c2.mkv") == nil, "cancelled files are not stored")
    FakeServer.fileDelay = 0

    // The queue survives the end of the app, and an expired login
    tokens.refreshToken = nil
    downloader.add(try item("later"), directoryPath: documents + "/Shows")
    try await Task.sleep(nanoseconds: 100_000_000)
    (downloader, recorder) = launch()
    check(recorder.events == ["added later"] && downloader.contains(itemID: "later"), "queue is restored")
    try await Task.sleep(nanoseconds: 200_000_000)
    check(recorder.events == ["added later"], "waits for the login")
    tokens.refreshToken = "R"
    downloader.fill()
    try await wait { recorder.count("finished") == 1 }
    check(content("/Shows/later.mkv") == "movie", "restored download")
    (downloader, recorder) = launch()
    check(recorder.events.isEmpty, "finished downloads are not restored")

    // The login expires with files in the queue
    tokens.refreshToken = "expired"
    FakeServer.reset { _, _ in (400, [:], #"{"error":"invalid_grant"}"#) }
    downloader.add(try item("last"), directoryPath: documents)
    try await wait { recorder.events.contains("paused") }
    check(recorder.events == ["added last", "paused"] && downloader.contains(itemID: "last"), "expired login pauses the queue")

    // iOS may suspend the app once the events were handled
    downloader.cancelAll()
    var isHandled = false
    downloader.handleBackgroundEvents { isHandled = true }
    downloader.urlSessionDidFinishEvents(forBackgroundURLSession: .shared)
    try await wait { isHandled }
    check(isHandled, "background events")

    try FileManager.default.removeItem(at: folder)
}

do {
    try await runTests()
    try await runDownloadTests()
    try await runFolderTests()
} catch {
    check(false, "unexpected error: \(error)")
}
print("\(failures) failures")
exit(failures == 0 ? 0 : 1)
