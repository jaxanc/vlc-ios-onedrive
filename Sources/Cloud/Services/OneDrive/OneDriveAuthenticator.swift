/*****************************************************************************
 * OneDriveAuthenticator.swift
 * VLC for iOS
 *****************************************************************************
 * Copyright (c) 2026 VideoLAN. All rights reserved.
 *
 * Refer to the COPYING file of the official project for license.
 *****************************************************************************/

import AuthenticationServices
import CryptoKit
import Foundation
import Security

enum OneDriveError: LocalizedError {
    case missingClientID
    case signInRequired
    case invalidResponse
    case server(status: Int, message: String?)

    var errorDescription: String? {
        switch self {
        case .missingClientID:
            return "This build has no OneDrive client ID. Set kVLCOneDriveClientID in VLCOneDriveConstants.h."
        case .signInRequired:
            return "Please log in to OneDrive again."
        case .invalidResponse:
            return "OneDrive sent an unexpected response."
        case .server(let status, let message):
            return message ?? "OneDrive error \(status): \(HTTPURLResponse.localizedString(forStatusCode: status))"
        }
    }
}

protocol OneDriveTokenStore: AnyObject {
    var refreshToken: String? { get set }
}

final class OneDriveKeychainStore: OneDriveTokenStore {
    private let query: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: "org.videolan.vlc.onedrive",
        kSecAttrAccount: "refreshToken"
    ]

    var refreshToken: String? {
        get {
            var result: CFTypeRef?
            let lookup = query.merging([kSecReturnData: true]) { $1 }
            guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess,
                  let data = result as? Data else {
                return nil
            }
            return String(data: data, encoding: .utf8)
        }
        set {
            SecItemDelete(query as CFDictionary)
            guard let newValue = newValue else {
                return
            }
            let item = query.merging([
                kSecValueData: Data(newValue.utf8),
                kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            ]) { $1 }
            let status = SecItemAdd(item as CFDictionary, nil)
            if status != errSecSuccess {
                NSLog("OneDrive: failed to store the login (%d)", Int(status))
            }
        }
    }
}

/// Signs in to a personal Microsoft account in the system's web browser, using the OAuth 2.0
/// authorization code flow with PKCE. The password is never visible to the app.
@MainActor
final class OneDriveAuthenticator: NSObject {
    private static let endpoint = "https://login.microsoftonline.com/consumers/oauth2/v2.0/"
    private static let scope = "https://graph.microsoft.com/Files.Read offline_access"

    private struct TokenResponse: Decodable {
        let access_token: String
        let refresh_token: String?
        let expires_in: Double
    }

    private struct TokenError: Decodable {
        let error: String
        let error_description: String?
    }

    private let clientID: String
    private let redirectScheme: String
    private let store: OneDriveTokenStore
    private let urlSession: URLSession

    private var accessToken: (value: String, expirationDate: Date)?
    private var refreshTask: Task<String, Error>?
    private var webSession: ASWebAuthenticationSession?
    private weak var anchor: ASPresentationAnchor?

    private var redirectURI: String {
        return redirectScheme + "://auth"
    }

    var isSignedIn: Bool {
        return store.refreshToken != nil
    }

    init(clientID: String, bundleIdentifier: String, store: OneDriveTokenStore, urlSession: URLSession) {
        self.clientID = clientID
        // The format the Microsoft Entra admin center generates for iOS apps
        self.redirectScheme = "msauth." + bundleIdentifier
        self.store = store
        self.urlSession = urlSession
        super.init()
    }

    // MARK: - Session

    func signIn(anchor: ASPresentationAnchor) async throws {
        guard !clientID.isEmpty else {
            throw OneDriveError.missingClientID
        }

        let verifier = Self.randomString()
        let state = Self.randomString()
        self.anchor = anchor
        defer { webSession = nil }

        let callbackURL: URL = try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(url: authorizationURL(verifier: verifier, state: state),
                                                     callbackURLScheme: redirectScheme) { url, error in
                if let url = url {
                    continuation.resume(returning: url)
                } else if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                    continuation.resume(throwing: CocoaError(.userCancelled))
                } else {
                    continuation.resume(throwing: error ?? OneDriveError.invalidResponse)
                }
            }
            session.presentationContextProvider = self
            webSession = session
            // The completion handler is also called if the session fails to start
            session.start()
        }

        let code = try Self.authorizationCode(from: callbackURL, state: state)
        _ = try await requestToken(["grant_type": "authorization_code",
                                    "code": code,
                                    "redirect_uri": redirectURI,
                                    "code_verifier": verifier])
    }

    func signOut() {
        refreshTask?.cancel()
        refreshTask = nil
        accessToken = nil
        store.refreshToken = nil
    }

    /// Returns a valid access token, renewing it if needed. Concurrent callers share one renewal.
    func validAccessToken() async throws -> String {
        if let accessToken = accessToken, accessToken.expirationDate > Date() {
            return accessToken.value
        }
        if let refreshTask = refreshTask {
            return try await refreshTask.value
        }
        guard let refreshToken = store.refreshToken else {
            throw OneDriveError.signInRequired
        }

        let task = Task {
            try await requestToken(["grant_type": "refresh_token", "refresh_token": refreshToken])
        }
        refreshTask = task
        defer {
            if refreshTask == task {
                refreshTask = nil
            }
        }
        return try await task.value
    }

    /// To be called when the server rejects a token before its expiration date.
    func invalidateAccessToken(_ token: String) {
        if accessToken?.value == token {
            accessToken = nil
        }
    }

    // MARK: - Requests

    func authorizationURL(verifier: String, state: String) -> URL {
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let query = Self.formEncoded(["client_id": clientID,
                                      "response_type": "code",
                                      "redirect_uri": redirectURI,
                                      "scope": Self.scope,
                                      "state": state,
                                      "code_challenge": challenge,
                                      "code_challenge_method": "S256",
                                      "prompt": "select_account"])
        return URL(string: Self.endpoint + "authorize?" + query)!
    }

    static func authorizationCode(from callbackURL: URL, state: String) throws -> String {
        let items = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? {
            return items.first { $0.name == name }?.value
        }

        guard value("state") == state else {
            throw OneDriveError.invalidResponse
        }
        if let error = value("error") {
            if error == "access_denied" {
                throw CocoaError(.userCancelled)
            }
            let description = value("error_description")?.replacingOccurrences(of: "+", with: " ")
            throw OneDriveError.server(status: 400, message: description ?? error)
        }
        guard let code = value("code") else {
            throw OneDriveError.invalidResponse
        }
        return code
    }

    func requestToken(_ parameters: [String: String]) async throws -> String {
        var request = URLRequest(url: URL(string: Self.endpoint + "token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let body = parameters.merging(["client_id": clientID, "scope": Self.scope]) { $1 }
        request.httpBody = Data(Self.formEncoded(body).utf8)

        let (data, response) = try await urlSession.data(for: request)
        // Don't bring back the session if the user logged out in the meantime
        try Task.checkCancellation()

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let error = try? JSONDecoder().decode(TokenError.self, from: data)
            if error?.error == "invalid_grant", parameters["grant_type"] == "refresh_token" {
                // The login expired or was revoked. For any other error, it is still worth a retry.
                accessToken = nil
                store.refreshToken = nil
                throw OneDriveError.signInRequired
            }
            throw OneDriveError.server(status: status, message: error?.error_description)
        }

        let token = try JSONDecoder().decode(TokenResponse.self, from: data)
        accessToken = (token.access_token, Date(timeIntervalSinceNow: token.expires_in - 120))
        if let refreshToken = token.refresh_token {
            store.refreshToken = refreshToken
        }
        return token.access_token
    }

    // MARK: - Helpers

    private static func randomString() -> String {
        return base64URL(SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) })
    }

    private static func base64URL(_ data: Data) -> String {
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func formEncoded(_ parameters: [String: String]) -> String {
        var allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        allowed.insert(charactersIn: "-._~")
        return parameters.sorted { $0.key < $1.key }.map { key, value in
            key + "=" + (value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
        }.joined(separator: "&")
    }
}

extension OneDriveAuthenticator: ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        return anchor ?? ASPresentationAnchor()
    }
}
