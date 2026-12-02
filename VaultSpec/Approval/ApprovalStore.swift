import Foundation
import LocalAuthentication
import Observation
import UIKit
import UserNotifications

/// Approving sign-ins to VaultSpec Pass. Pass's setup QR for an authenticator app carries a one-time
/// `vsapprove` token; scanning it here while signed in to VaultSpec Cloud claims it, and Cloud returns
/// a secret that lets this device answer that account's sign-in requests. The secret belongs to the
/// code it came with and lives only in this device's Keychain: never in backups, exports or Scan & Connect.
///
/// The approval calls carry only the secret, no Cloud session. Cloud forgets an approver when
/// two-step sign-in is turned off or set up again; calls then fail with "not_an_approver" and the
/// secret is dropped.
@Observable
final class ApprovalStore {
    enum Outcome: Equatable { case approved, denied, wrongNumber, gone }

    /// A sign-in waiting for this device, for one of its codes.
    struct Pending: Identifiable, Equatable {
        let accountID: UUID
        let label: String
        let request: CloudAPI.SignInRequest
        var id: String { request.id }
    }

    /// What this device keeps per approving code.
    private nonisolated struct Approver: Codable {
        var secret: String
        var label: String
        /// The APNs token Cloud has for it.
        var pushToken: String?
    }

    private let api: CloudAPI
    /// The sign-in waiting for an answer on this device.
    private(set) var pending: Pending?
    /// A one-line result of setting up approvals, for the screen to show.
    var notice: String?

    /// This device's APNs token, once iOS has handed it over.
    private var pushToken: String?

    /// Debug builds get their pushes from the APNs sandbox.
    private static var platform: String {
        #if DEBUG
        "apns-sandbox"
        #else
        "apns"
        #endif
    }

    init(api: CloudAPI) {
        self.api = api
        PushRelay.shared.store = self
        if hasApprovers { PushRelay.registerForPushes() }
    }

    var hasApprovers: Bool { !approvers.isEmpty }

    func approves(_ account: Account) -> Bool { approvers[account.id] != nil }

    private var approvers: [UUID: Approver] {
        get { Keychain.read(.approvers).flatMap { try? JSONDecoder().decode([UUID: Approver].self, from: $0) } ?? [:] }
        set {
            if newValue.isEmpty { Keychain.delete(.approvers) }
            else if let data = try? JSONEncoder().encode(newValue) { try? Keychain.save(data, as: .approvers) }
        }
    }

    /// Sets this device up to approve sign-ins for the account whose setup QR carried `token`, tied to
    /// `account`, which was just added. Needs a Cloud session (an Authenticator one is enough). The
    /// code stays either way; `notice` says how it went.
    func claim(token claimToken: String, for account: Account) async {
        guard await api.email != nil else {
            notice = "Sign in to VaultSpec to approve sign-ins"
            return
        }
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        PushRelay.registerForPushes()
        // The token usually arrives within a moment; if not, it's sent once it does
        for _ in 0..<15 where pushToken == nil { try? await Task.sleep(for: .milliseconds(200)) }
        let token = pushToken
        do {
            let approver = try await api.claimApprover(token: claimToken, platform: token == nil ? "none" : Self.platform, pushToken: token)
            approvers[account.id] = Approver(secret: approver.secret, label: Self.label(account), pushToken: token)
            notice = "This device can now approve VaultSpec Pass sign-ins"
        } catch let failure as CloudAPI.Failure {
            switch failure.code {
            case "unauthorized": notice = "Sign in to VaultSpec to approve sign-ins"
            case "wrong_account": notice = "This code is for a different VaultSpec account"
            case "claim_expired": notice = "Setup expired, start again in Pass"
            default: notice = failure.message
            }
        } catch {
            notice = error.localizedDescription
        }
    }

    /// The code was deleted from the app: Cloud stops sending its sign-ins here.
    func remove(_ account: Account) async {
        guard let approver = approvers[account.id] else { return }
        drop(account.id)
        try? await api.removeApprover(secret: approver.secret)
    }

    /// A new APNs token: sent to Cloud for every approver that has another one.
    func received(pushToken token: String) async {
        pushToken = token
        for (id, approver) in approvers where approver.pushToken != token {
            do {
                try await api.updateApprover(secret: approver.secret, platform: Self.platform, pushToken: token)
                approvers[id]?.pushToken = token
            } catch let failure as CloudAPI.Failure where failure.code == "not_an_approver" {
                drop(id)
            } catch {}
        }
    }

    /// Asks Cloud for a sign-in waiting on any approver. Quietly does nothing while offline.
    func refresh() async {
        var found: Pending?
        var reached = false
        for (id, approver) in approvers {
            do {
                if let request = try await api.pendingApproval(secret: approver.secret) {
                    found = found ?? Pending(accountID: id, label: approver.label, request: request)
                }
                reached = true
            } catch let failure as CloudAPI.Failure where failure.code == "not_an_approver" {
                drop(id)
            } catch {}
        }
        if reached || found != nil {
            pending = found
        } else if let pending, (Self.date(pending.request.expiresAt) ?? .distantPast) < .now {
            // Offline: keep showing what was there until it expires
            self.pending = nil
        }
    }

    /// Answers `pending`: `number` approves when it's the one shown on the other device (a wrong
    /// one denies), nil denies.
    func answer(_ pending: Pending, number: Int?) async throws -> Outcome {
        guard let approver = approvers[pending.accountID] else { return .gone }
        defer {
            if self.pending?.id == pending.id { self.pending = nil }
            UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        }
        do {
            let decision = try await api.decideApproval(secret: approver.secret, id: pending.request.id, number: number)
            if decision.status == "approved" { return .approved }
            return decision.reason == "wrong_number" ? .wrongNumber : .denied
        } catch let failure as CloudAPI.Failure where ["request_expired", "not_found", "not_an_approver"].contains(failure.code) {
            if failure.code == "not_an_approver" { drop(pending.accountID) }
            return .gone
        }
    }

    /// Hides `pending` without answering it.
    func dismiss(_ pending: Pending) {
        if self.pending?.id == pending.id { self.pending = nil }
    }

    private func drop(_ id: UUID) {
        approvers[id] = nil
        if pending?.accountID == id { pending = nil }
    }

    private static func label(_ account: Account) -> String {
        [account.issuer, account.name].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Face ID, Touch ID or the passcode before an approval is sent.
    static func confirmOwner() async throws {
        let context = LAContext()
        context.localizedCancelTitle = "Cancel"
        try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Approve signing in to VaultSpec Pass")
    }

    static func date(_ iso: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: iso) ?? ISO8601DateFormatter().date(from: iso)
    }
}

/// Hands APNs registration and notification taps from UIKit to the `ApprovalStore`.
final class PushRelay: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    static let shared = PushRelay()
    weak var store: ApprovalStore?

    static func registerForPushes() {
        UIApplication.shared.registerForRemoteNotifications()
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { await store?.received(pushToken: token) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        // No pushes (simulator, or no network): requests still show whenever the app is opened
    }

    /// A request arriving while the app is open goes straight to the approval screen.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        guard Self.isSignInRequest(notification) else { return [.banner, .sound] }
        await store?.refresh()
        return []
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        if Self.isSignInRequest(response.notification) { await store?.refresh() }
    }

    private static func isSignInRequest(_ notification: UNNotification) -> Bool {
        notification.request.content.userInfo["type"] as? String == "sign_in_request"
    }
}
