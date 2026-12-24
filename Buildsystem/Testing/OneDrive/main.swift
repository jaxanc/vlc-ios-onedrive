// Tests the OneDrive login and client against a fake server, without an app or a simulator:
// swiftc Sources/Cloud/Services/OneDrive/*.swift Buildsystem/Testing/OneDrive/main.swift -o build/onedrive && build/onedrive

import Foundation

final class FakeServer: URLProtocol {
    typealias Reply = (status: Int, headers: [String: String], body: String)
    static let lock = NSLock()
    static var handler: (URLRequest, String) -> Reply = { _, _ in (500, [:], "") }
    static var requests = [URLRequest]()

    override class func canInit(with request: URLRequest) -> Bool { return true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { return request }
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

        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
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

    // Downloads use a new URL, without the token
    FakeServer.reset { request, _ in
        request.url!.host == "d.example" ? (200, [:], "movie") : (200, [:], #"{"id":"2","@microsoft.graph.downloadUrl":"https://d.example/new"}"#)
    }
    func download() async -> (String?, Error?) {
        return await withCheckedContinuation { continuation in
            _ = client.download(items[1]) { location, error in
                continuation.resume(returning: (location.flatMap { try? String(contentsOf: $0, encoding: .utf8) }, error))
            }
        }
    }
    let (content, _) = await download()
    check(content == "movie", "download")
    let fileRequest = FakeServer.requests.first { $0.url!.host == "d.example" }
    check(fileRequest?.url?.path == "/new" && fileRequest?.value(forHTTPHeaderField: "Authorization") == nil, "download request")

    // Authenticated download URLs, which replace the pre-authenticated ones
    FakeServer.reset { request, _ in
        request.url!.path.hasSuffix("contentStream") ? (200, [:], "movie") : (200, [:], #"{"id":"2","@microsoft.graph.downloadUrl":"https://graph.microsoft.com/v1.0/contentStream"}"#)
    }
    _ = await download()
    check(FakeServer.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer A1", "authenticated download")

    FakeServer.reset { request, _ in
        request.url!.host == "d.example" ? (403, [:], "expired") : (200, [:], #"{"id":"2","@microsoft.graph.downloadUrl":"https://d.example/new"}"#)
    }
    let (rejected, error) = await download()
    check(rejected == nil && error != nil, "error page is not a movie")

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

do {
    try await runTests()
} catch {
    check(false, "unexpected error: \(error)")
}
print("\(failures) failures")
exit(failures == 0 ? 0 : 1)
