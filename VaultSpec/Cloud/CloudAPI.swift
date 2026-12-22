import Foundation
import VaultSpecAccount

/// Client for the VaultSpec Cloud API (the same service the Android app uses).
///
/// Sign-in is two steps: the account password triggers an emailed six-digit code, and the
/// password plus that code returns a short-lived access token and a single-use refresh token.
/// The session is kept in the Keychain on this device only.
///
/// Version 2 accounts (a username, OPAQUE sign-in, keys made on the device) go through the vaultspec-account
/// library instead: the password never leaves the device and no emailed code is needed.
actor CloudAPI {
    nonisolated struct Session: Codable, Sendable {
        var email: String
        var accessToken: String
        var refreshToken: String
        /// A version 2 account: its password is proved with OPAQUE, never sent. Missing in sessions saved before.
        var v2: Bool? = nil
    }

    nonisolated struct BackupMeta: Codable, Sendable {
        let id: String
        let keyId: String
        let sizeBytes: Int
        let createdAt: String
    }

    nonisolated struct RemoteBackup: Codable, Sendable {
        let id: String
        let keyId: String
        let createdAt: String
        let payload: String
    }

    nonisolated struct Failure: LocalizedError, Sendable {
        let code: String
        let message: String
        var errorDescription: String? { message }

        static let offline = Failure(code: "offline", message: "Can't reach VaultSpec Cloud. Check your connection and try again.")
        static let signedOut = Failure(code: "unauthorized", message: "Your session has ended. Sign in again.")
    }

    nonisolated static let baseURL: URL = {
        #if DEBUG
        // `-cloudBaseURL http://127.0.0.1:8080` points a debug build at a local server
        if let override = UserDefaults.standard.string(forKey: "cloudBaseURL"), let url = URL(string: override) {
            return url
        }
        #endif
        return URL(string: "https://api.vaultspec.in")!
    }()

    private let baseURL: URL
    private let urlSession: URLSession
    private let accounts: AccountClient
    private var v2Available: Bool?
    private(set) var session: Session?

    init(baseURL: URL = CloudAPI.baseURL) {
        self.baseURL = baseURL
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        urlSession = URLSession(configuration: configuration)
        accounts = AccountClient(baseURL: baseURL, app: Self.app, device: Self.device, session: urlSession)
        session = Keychain.read(.cloudSession).flatMap { try? JSONDecoder().decode(Session.self, from: $0) }
    }

    var email: String? { session?.email }

    // MARK: Account

    /// Creates the account and emails a code. The response is the same if the email is taken.
    func register(email: String, password: String) async throws {
        _ = try await send("POST", "/v1/auth/register", body: ["email": email, "password": password])
    }

    /// Tells Cloud which app is signing in.
    private static let app = "authenticator"
    private static var device: String {
        #if targetEnvironment(macCatalyst)
        "mac"
        #else
        "ios"
        #endif
    }

    /// Sign-in step 1: checks the password and emails a code. Authenticator always signs in with an
    /// emailed code, even with two-step sign-in on: the authenticator codes may live in this very
    /// app, so asking for one could lock the user out.
    func requestCode(email: String, password: String) async throws {
        _ = try await send("POST", "/v1/auth/login", body: ["email": email, "password": password, "app": Self.app])
    }

    /// Sign-in step 2: exchanges the password and the emailed code for a session. The session only
    /// works for Authenticator's own features (backups, Scan & Connect, approving sign-ins).
    @discardableResult
    func verify(email: String, password: String, code: String) async throws -> Session {
        struct Response: Decodable { let email: String?; let accessToken: String; let refreshToken: String }
        let data = try await send("POST", "/v1/auth/login/verify", body: [
            "email": email, "password": password, "code": code, "app": Self.app,
        ])
        let response = try decode(Response.self, data)
        let session = Session(email: response.email ?? email, accessToken: response.accessToken, refreshToken: response.refreshToken)
        store(session)
        return session
    }

    /// Emails a 6-digit code for a new account password, if the address has an account.
    func forgotPassword(email: String) async throws {
        _ = try await send("POST", "/v1/auth/forgot", body: ["email": email])
    }

    /// Sets a new account password with the emailed code. Every device is signed out.
    func resetPassword(email: String, code: String, newPassword: String) async throws {
        _ = try await send("POST", "/v1/auth/reset", body: ["email": email, "code": code, "password": newPassword])
    }

    /// Signs out locally even when the server can't be reached.
    func signOut() async {
        if let refreshToken = session?.refreshToken {
            _ = try? await send("POST", "/v1/auth/logout", body: ["refreshToken": refreshToken])
        }
        store(nil)
    }

    /// Deletes the account and every backup in it.
    func deleteAccount(password: String) async throws {
        if session?.v2 == true {
            // Version 2: a fresh OPAQUE check stands in for the password, which never leaves this device
            _ = try await authorized("GET", "/v2/account")          // refreshes the access token if it expired
            guard let current = session else { throw Failure.signedOut }
            let token = try await v2 { try await self.accounts.reauth(session: AccountSession(accessToken: current.accessToken, refreshToken: ""), password: password) }
            _ = try await authorized("DELETE", "/v2/account", body: ["reauthToken": token])
        } else {
            _ = try await authorized("DELETE", "/v1/account", body: ["password": password])
        }
        store(nil)
    }

    // MARK: Version 2 accounts (spec/account.md in vaultspec-account)

    /// Whether Cloud has version 2 accounts on (then new accounts take a username). Checked once.
    func accountsV2() async -> Bool {
        if let v2Available { return v2Available }
        let on = await accounts.available()
        v2Available = on
        return on
    }

    func checkName(_ name: String) async throws -> NameStatus {
        try await v2 { try await self.accounts.checkName(name) }
    }

    /// Signs in with OPAQUE. False when the name is an outside email with no version 2 account: use [requestCode].
    func signInV2(name: String, password: String) async throws -> Bool {
        switch try await v2({ try await self.accounts.signIn(name: name, password: password) }) {
        case .signedIn(let signedIn):
            adopt(signedIn)
            return true
        case .failed(let legacy):
            if legacy { return false }
            throw Failure(code: "invalid_credentials", message: "Wrong username or password.")
        case .twoFactorRequired:
            // Cloud never asks Authenticator for a two-step code: the codes may live in this app
            throw Failure(code: "bad_response", message: "VaultSpec Cloud asked for a code this app can't give.")
        }
    }

    /// A version 2 account: signs in and returns its recovery key, to show once.
    func createAccount(name: String, domain: String, password: String) async throws -> String {
        let made = try await v2 { try await self.accounts.signUp(name: name, domain: domain, password: password) }
        adopt(made.signedIn)
        return made.recoveryKey
    }

    /// After the emailed-code sign-in of an older account: moves it to version 2 with the password just checked.
    /// Returns its new recovery key, to show once, or nil when Cloud doesn't have version 2 on.
    func upgradeIfAvailable(password: String) async throws -> String? {
        guard await accountsV2(), var current = session else { return nil }
        let tokens = AccountSession(accessToken: current.accessToken, refreshToken: current.refreshToken)
        let up = try await v2 { try await self.accounts.upgrade(session: tokens, password: password) }
        current.v2 = true
        if let main = up.account.mainAddress { current.email = main }
        store(current)
        return up.recoveryKey
    }

    /// Forgot the password (version 2): the recovery key. With a confirmed recovery address the first call emails a code.
    func startRecovery(name: String, recoveryKey: String, code: String?) async throws -> RecoveryStart {
        try await v2 { try await self.accounts.startRecovery(name: name, recoveryKey: recoveryKey, code: code) }
    }

    /// A new password after [startRecovery]. Every device is signed out; this one comes back signed in.
    func finishRecovery(_ verified: RecoveryVerified, newPassword: String) async throws {
        adopt(try await v2 { try await self.accounts.finishRecovery(verified, newPassword: newPassword) })
    }

    private func adopt(_ signedIn: SignedIn) {
        store(Session(
            email: signedIn.account.mainAddress ?? signedIn.account.username ?? "",
            accessToken: signedIn.session.accessToken,
            refreshToken: signedIn.session.refreshToken,
            v2: true
        ))
    }

    /// Runs an account library call with this client's errors.
    private func v2<T: Sendable>(_ work: @Sendable () async throws -> T) async throws -> T {
        do {
            return try await work()
        } catch let error as AccountClientError {
            switch error {
            case .server(_, let code, let message): throw Failure(code: code, message: message)
            case .offline: throw Failure.offline
            case .unexpected: throw Failure(code: "bad_response", message: "VaultSpec Cloud sent a response this version can't read.")
            }
        } catch let error as AccountError {
            switch error {
            case .WrongPassword: throw Failure(code: "invalid_credentials", message: "Incorrect account password.")
            case .BadRecoveryKey: throw Failure(code: "recovery_key_invalid", message: "That isn't a recovery key. Check it and try again.")
            case .WrongKey: throw Failure(code: "recovery_failed", message: "That recovery key doesn't match this account.")
            case .Invalid: throw Failure(code: "bad_response", message: "VaultSpec Cloud sent a response this version can't read.")
            }
        }
    }

    // MARK: Backups

    func upload(keyId: String, payload: String) async throws -> BackupMeta {
        try decode(BackupMeta.self, try await authorized("POST", "/v1/backups", body: ["keyId": keyId, "payload": payload]))
    }

    func listBackups() async throws -> [BackupMeta] {
        struct Response: Decodable { let backups: [BackupMeta] }
        return try decode(Response.self, try await authorized("GET", "/v1/backups")).backups
    }

    /// The newest backup, or nil when the account has none.
    func latestBackup() async throws -> RemoteBackup? {
        do {
            return try decode(RemoteBackup.self, try await authorized("GET", "/v1/backups/latest"))
        } catch let failure as Failure where failure.code == "not_found" {
            return nil
        }
    }

    // MARK: Scan & Connect

    nonisolated struct Pairing: Codable, Sendable {
        let id: String
        let token: String
        let expiresAt: String
    }

    /// Uploads a one-time snapshot for a new device and returns the token to show as a QR code.
    func startPairing(keyId: String, payload: String) async throws -> Pairing {
        try decode(Pairing.self, try await authorized("POST", "/v1/pairing", body: ["keyId": keyId, "payload": payload]))
    }

    /// "pending", "claimed" or "expired".
    func pairingStatus(id: String) async throws -> String {
        struct Response: Decodable { let status: String }
        return try decode(Response.self, try await authorized("GET", "/v1/pairing/\(id)")).status
    }

    func cancelPairing(id: String) async {
        _ = try? await authorized("DELETE", "/v1/pairing/\(id)")
    }

    /// The new device: claims the scanned token, signs in to the same account and returns the snapshot.
    func claimPairing(token: String) async throws -> String {
        struct Response: Decodable { let email: String; let payload: String; let accessToken: String; let refreshToken: String }
        let response = try decode(Response.self, try await send("POST", "/v1/pairing/claim", body: ["token": token]))
        store(Session(email: response.email, accessToken: response.accessToken, refreshToken: response.refreshToken))
        return response.payload
    }

    // MARK: Approving sign-ins

    nonisolated struct Approver: Decodable, Sendable {
        let id: String
        let secret: String
    }

    /// A sign-in waiting for this device's answer: the person signing in sees one of `choices`.
    nonisolated struct SignInRequest: Decodable, Sendable, Identifiable, Equatable {
        let id: String
        let choices: [Int]
        let app: String
        let createdAt: String
        let expiresAt: String
    }

    nonisolated struct Decision: Decodable, Sendable {
        /// "approved" or "denied"; `reason` is "wrong_number" when the wrong number was picked.
        let status: String
        let reason: String?
    }

    /// Claims the `vsapprove` token from VaultSpec Pass's authenticator setup QR, making this device an
    /// approver for that account. Needs the session of the same account: "wrong_account" otherwise,
    /// "claim_expired" once the setup window has passed. The other approver calls carry only the
    /// returned secret, no session.
    func claimApprover(token: String, platform: String, pushToken: String?) async throws -> Approver {
        var body = ["token": token, "platform": platform]
        if let pushToken { body["pushToken"] = pushToken }
        return try decode(Approver.self, try await authorized("POST", "/v1/approvers/claim", body: body))
    }

    func updateApprover(secret: String, platform: String, pushToken: String?) async throws {
        var body = ["secret": secret, "platform": platform]
        if let pushToken { body["pushToken"] = pushToken }
        _ = try await send("PUT", "/v1/approvers/self", body: body)
    }

    func removeApprover(secret: String) async throws {
        _ = try await send("POST", "/v1/approvers/self/remove", body: ["secret": secret])
    }

    func pendingApproval(secret: String) async throws -> SignInRequest? {
        struct Response: Decodable { let request: SignInRequest? }
        return try decode(Response.self, try await send("POST", "/v1/approvals/pending", body: ["secret": secret])).request
    }

    /// Approves with the picked `number` (a wrong one denies), or denies when it's nil.
    func decideApproval(secret: String, id: String, number: Int?) async throws -> Decision {
        struct Body: Encodable { let secret: String; let decision: String; let number: Int? }
        let json = try JSONEncoder().encode(Body(secret: secret, decision: number == nil ? "deny" : "approve", number: number))
        return try decode(Decision.self, try await send("POST", "/v1/approvals/\(id)", json: json, token: nil))
    }

    // MARK: Transport

    private func store(_ session: Session?) {
        self.session = session
        if let session, let data = try? JSONEncoder().encode(session) {
            try? Keychain.save(data, as: .cloudSession)
        } else {
            Keychain.delete(.cloudSession)
        }
    }

    /// Sends with the access token, refreshing it once if the server says it expired.
    private func authorized(_ method: String, _ path: String, body: [String: String]? = nil) async throws -> Data {
        try await authorized(method, path, json: try body.map { try JSONEncoder().encode($0) })
    }

    private func authorized(_ method: String, _ path: String, json: Data?) async throws -> Data {
        guard let current = session else { throw Failure.signedOut }
        do {
            return try await send(method, path, json: json, token: current.accessToken)
        } catch let failure as Failure where failure.code == "unauthorized" {
            let refreshed = try await refresh(current)
            return try await send(method, path, json: json, token: refreshed.accessToken)
        }
    }

    private func refresh(_ stale: Session) async throws -> Session {
        // Another call may already have rotated the token while this one waited
        if let session, session.refreshToken != stale.refreshToken { return session }
        struct Response: Decodable { let accessToken: String; let refreshToken: String }
        do {
            let response = try decode(Response.self, try await send("POST", "/v1/auth/refresh", body: ["refreshToken": stale.refreshToken]))
            let session = Session(email: stale.email, accessToken: response.accessToken, refreshToken: response.refreshToken, v2: stale.v2)
            store(session)
            return session
        } catch let failure as Failure where failure.code == "unauthorized" {
            store(nil)
            throw Failure.signedOut
        }
    }

    private func send(_ method: String, _ path: String, body: [String: String]? = nil, token: String? = nil) async throws -> Data {
        try await send(method, path, json: try body.map { try JSONEncoder().encode($0) }, token: token)
    }

    private func send(_ method: String, _ path: String, json: Data?, token: String?) async throws -> Data {
        var request = URLRequest(url: baseURL.appending(path: path))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let json {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = json
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await urlSession.data(for: request)
        } catch {
            throw Failure.offline
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            struct ErrorBody: Decodable { let error: String?; let message: String? }
            let parsed = try? JSONDecoder().decode(ErrorBody.self, from: data)
            if status == 401, parsed?.error == nil || parsed?.error == "unauthorized" { throw Failure.signedOut }
            throw Failure(
                code: parsed?.error ?? "http_\(status)",
                message: parsed?.message ?? "VaultSpec Cloud returned an error (\(status)). Try again."
            )
        }
        return data
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw Failure(code: "bad_response", message: "VaultSpec Cloud sent a response this version can't read.")
        }
    }
}
