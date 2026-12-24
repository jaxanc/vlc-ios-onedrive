/*****************************************************************************
 * OneDriveClient.swift
 * VLC for iOS
 *****************************************************************************
 * Copyright (c) 2026 VideoLAN. All rights reserved.
 *
 * Refer to the COPYING file of the official project for license.
 *****************************************************************************/

import AuthenticationServices
import Foundation

/// A file or a folder in OneDrive.
@objc(VLCOneDriveItem)
final class OneDriveItem: NSObject, Decodable {
    @objc let itemID: String
    @objc let name: String
    @objc let size: Int64
    @objc let isFolder: Bool
    @objc let isAudio: Bool
    @objc let isVideo: Bool
    /// In milliseconds, 0 if unknown
    @objc let duration: Int64
    /// Percent-encoded, like "/drive/root:/Videos/Some%20Show"
    @objc let parentPath: String?
    @objc let thumbnailURL: URL?
    /// Only valid for a limited time after the item was requested
    @objc let downloadURL: URL?

    private struct Payload: Decodable {
        struct Facet: Decodable {}
        struct Media: Decodable { let duration: Double? }
        struct Parent: Decodable { let path: String? }
        struct Thumbnail: Decodable { let url: String? }
        struct ThumbnailSet: Decodable { let medium: Thumbnail? }

        let id: String
        let name: String?
        let size: Int64?
        let folder: Facet?
        let audio: Media?
        let video: Media?
        let parentReference: Parent?
        let thumbnails: [ThumbnailSet]?
        let downloadURL: String?

        enum CodingKeys: String, CodingKey {
            case id, name, size, folder, audio, video, parentReference, thumbnails
            case downloadURL = "@microsoft.graph.downloadUrl"
        }
    }

    init(from decoder: Decoder) throws {
        let payload = try Payload(from: decoder)
        itemID = payload.id
        name = payload.name ?? ""
        size = payload.size ?? 0
        isFolder = payload.folder != nil
        isAudio = payload.audio != nil
        isVideo = payload.video != nil
        duration = Int64(payload.video?.duration ?? payload.audio?.duration ?? 0)
        parentPath = payload.parentReference?.path
        thumbnailURL = payload.thumbnails?.first?.medium?.url.flatMap { URL(string: $0) }
        downloadURL = payload.downloadURL.flatMap { URL(string: $0) }
        super.init()
    }
}

/// Accesses the files of a personal OneDrive with the Microsoft Graph API.
/// To be used on the main thread.
@objc(VLCOneDriveClient)
@MainActor
final class OneDriveClient: NSObject {
    private static let host = "graph.microsoft.com"
    private static let drive = "https://graph.microsoft.com/v1.0/me/drive/"
    private static let maximumAttempts = 4

    private struct Page: Decodable {
        let value: [OneDriveItem]
        let nextLink: String?

        enum CodingKeys: String, CodingKey {
            case value
            case nextLink = "@odata.nextLink"
        }
    }

    private struct ErrorResponse: Decodable {
        struct Details: Decodable { let message: String? }
        let error: Details
    }

    let authenticator: OneDriveAuthenticator
    private let urlSession: URLSession

    @objc var isSignedIn: Bool {
        return authenticator.isSignedIn
    }

    init(authenticator: OneDriveAuthenticator, urlSession: URLSession) {
        self.authenticator = authenticator
        self.urlSession = urlSession
        super.init()
    }

    @objc convenience init(clientID: String) {
        let urlSession = URLSession(configuration: .default)
        let authenticator = OneDriveAuthenticator(clientID: clientID,
                                                  bundleIdentifier: Bundle.main.bundleIdentifier ?? "",
                                                  store: OneDriveKeychainStore(),
                                                  urlSession: urlSession)
        self.init(authenticator: authenticator, urlSession: urlSession)
    }

    // MARK: - Session

    /// Fails with NSUserCancelledError if the user closed the login.
    @objc(signInWithAnchor:completionHandler:)
    func signIn(anchor: ASPresentationAnchor, completionHandler: @escaping (Error?) -> Void) {
        Task {
            do {
                try await authenticator.signIn(anchor: anchor)
                completionHandler(nil)
            } catch {
                completionHandler(error)
            }
        }
    }

    @objc func signOut() {
        authenticator.signOut()
    }

    // MARK: - Items

    /// Lists the root folder if there is no item ID. The completion handler is called on the main thread.
    @objc(loadChildrenOfItemWithID:completionHandler:)
    func loadChildren(ofItemWithID itemID: String?, completionHandler: @escaping ([OneDriveItem]?, Error?) -> Void) {
        Task {
            do {
                completionHandler(try await children(ofItemWithID: itemID), nil)
            } catch {
                completionHandler(nil, error)
            }
        }
    }

    func children(ofItemWithID itemID: String?) async throws -> [OneDriveItem] {
        let folder = itemID.map { "items/" + Self.pathEncoded($0) } ?? "root"
        var nextURL = URL(string: Self.drive + folder + "/children?$top=200&$expand=thumbnails")
        var items = [OneDriveItem]()

        while let url = nextURL {
            let page: Page = try await get(url)
            items += page.value
            nextURL = page.nextLink.flatMap { URL(string: $0) }
        }
        return items
    }

    /// Downloads the file to a temporary location. The completion handler is called on an arbitrary
    /// thread, and the file is removed as soon as it returns.
    @objc(downloadItem:completionHandler:)
    func download(_ item: OneDriveItem, completionHandler: @escaping (URL?, Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: max(item.size, 1))
        Task {
            do {
                let request = try await downloadRequest(for: item)
                let task = urlSession.downloadTask(with: request) { location, response, error in
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    if let error = error {
                        completionHandler(nil, error)
                    } else if let location = location, status == 200 {
                        completionHandler(location, nil)
                    } else {
                        completionHandler(nil, OneDriveError.server(status: status, message: nil))
                    }
                }
                progress.addChild(task.progress, withPendingUnitCount: progress.totalUnitCount)
                task.resume()
            } catch {
                completionHandler(nil, error)
            }
        }
        return progress
    }

    private func downloadRequest(for item: OneDriveItem) async throws -> URLRequest {
        // The item may have been waiting for hours, so its own download URL might be expired
        let currentItem: OneDriveItem = try await get(URL(string: Self.drive + "items/" + Self.pathEncoded(item.itemID))!)
        guard let url = currentItem.downloadURL else {
            throw OneDriveError.invalidResponse
        }

        var request = URLRequest(url: url)
        // Usually, the URL is pre-authenticated and on another host, which must not get to see the token
        if url.host == Self.host {
            request.setValue("Bearer " + (try await authenticator.validAccessToken()), forHTTPHeaderField: "Authorization")
        }
        return request
    }

    // MARK: - Requests

    private func get<Response: Decodable>(_ url: URL) async throws -> Response {
        guard url.scheme == "https", url.host == Self.host else {
            throw OneDriveError.invalidResponse
        }

        var attempt = 1
        while true {
            let token = try await authenticator.validAccessToken()
            var request = URLRequest(url: url)
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")

            let (data, response) = try await urlSession.data(for: request)
            guard let response = response as? HTTPURLResponse else {
                throw OneDriveError.invalidResponse
            }

            switch response.statusCode {
            case 200:
                return try JSONDecoder().decode(Response.self, from: data)
            case 401 where attempt == 1:
                authenticator.invalidateAccessToken(token)
            case 429 where attempt < Self.maximumAttempts, 503 where attempt < Self.maximumAttempts:
                // Large folders with many subfolders can exceed the request limit
                let delay = response.value(forHTTPHeaderField: "Retry-After").flatMap { Double($0) } ?? Double(attempt * 2)
                try await Task.sleep(nanoseconds: UInt64(min(max(delay, 0), 60) * 1_000_000_000))
            default:
                let error = try? JSONDecoder().decode(ErrorResponse.self, from: data)
                throw OneDriveError.server(status: response.statusCode, message: error?.error.message)
            }
            attempt += 1
        }
    }

    private static func pathEncoded(_ itemID: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove("/")
        return itemID.addingPercentEncoding(withAllowedCharacters: allowed) ?? itemID
    }
}
