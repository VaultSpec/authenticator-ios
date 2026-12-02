import Foundation
import LocalAuthentication
import Observation
import UIKit
import UserNotifications

/// Approving sign-ins to VaultSpec Pass from this device. When it's on, Pass can ask this device to
/// confirm a sign-in instead of asking for a code: it shows three numbers and the person picks the
/// one Pass shows, after Face ID, Touch ID or the passcode.
///
/// The approver secret lives in the Keychain. Cloud forgets the approver when the account password
/// changes; calls then fail with "not_an_approver" and the switch turns itself off.
@Observable
final class ApprovalStore {
    enum Outcome: Equatable { case approved, denied, wrongNumber, gone }

    private let api: CloudAPI
    private(set) var isEnabled: Bool
    /// The sign-in waiting for an answer on this device.
    private(set) var pending: CloudAPI.SignInRequest?

    /// This device's APNs token, once iOS has handed it over.
    private var pushToken: String?
    /// The token Cloud has for this approver, so a new one is only sent when it changes.
    private var sentPushToken: String? {
        get { UserDefaults.standard.string(forKey: Self.sentPushTokenKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.sentPushTokenKey) }
    }
    private static let sentPushTokenKey = "approvals.sentPushToken"

    /// Debug builds get their pushes from the APNs sandbox.
    private static var platform: String {
        #if DEBUG
        "apns-sandbox"
        #else
        "apns"
        #endif
    }

    /// Approving needs a device that's with you; the Mac app leaves it to iPhone and iPad.
    static var isAvailable: Bool {
        #if targetEnvironment(macCatalyst)
        false
        #else
        true
        #endif
    }

    init(api: CloudAPI) {
        self.api = api
        isEnabled = Keychain.read(.approverSecret) != nil
        PushRelay.shared.store = self
        if isEnabled { PushRelay.registerForPushes() }
    }

    private var secret: String? { Keychain.read(.approverSecret).map { String(decoding: $0, as: UTF8.self) } }

    /// Whether this device has Face ID, Touch ID or a passcode, which approving needs.
    static var canConfirmOwner: Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
    }

    /// Turns approving on. Throws `CloudAPI.Failure` "code_required" when the account needs an
    /// authenticator or recovery code; call again with `code`.
    func enable(code: String? = nil) async throws {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        PushRelay.registerForPushes()
        // The token usually arrives within a moment; if not, it's sent once it does
        for _ in 0..<15 where pushToken == nil { try? await Task.sleep(for: .milliseconds(200)) }
        let token = pushToken
        let approver = try await api.enrollApprover(
            platform: token == nil ? "none" : Self.platform, pushToken: token,
            code: code?.trimmingCharacters(in: .whitespacesAndNewlines))
        try Keychain.save(Data(approver.secret.utf8), as: .approverSecret)
        sentPushToken = token
        isEnabled = true
    }

    /// Turns approving off; on this device even if Cloud can't be reached.
    func disable() async {
        let secret = secret
        clearLocal()
        if let secret { try? await api.removeApprover(secret: secret) }
    }

    /// Forgets approving on this device, e.g. after the account was deleted.
    func clearLocal() {
        Keychain.delete(.approverSecret)
        sentPushToken = nil
        isEnabled = false
        pending = nil
    }

    /// A new APNs token: sent to Cloud when it changed. Arrives on every launch while enabled.
    func received(pushToken token: String) async {
        pushToken = token
        guard let secret, token != sentPushToken else { return }
        if (try? await guarded({ try await api.updateApprover(secret: secret, platform: Self.platform, pushToken: token) })) != nil {
            sentPushToken = token
        }
    }

    /// Asks Cloud for a sign-in waiting on this device. Quietly does nothing while off or offline.
    func refresh() async {
        guard let secret else { return }
        do {
            pending = try await guarded { try await api.pendingApproval(secret: secret) }
        } catch {
            // Offline: keep showing what was there until it expires
            if let pending, (Self.date(pending.expiresAt) ?? .distantPast) < .now { self.pending = nil }
        }
    }

    /// Answers `request`: `number` approves when it's the one shown on the other device (a wrong
    /// one denies), nil denies.
    func answer(_ request: CloudAPI.SignInRequest, number: Int?) async throws -> Outcome {
        guard let secret else { return .gone }
        defer {
            if pending?.id == request.id { pending = nil }
            UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        }
        do {
            let decision = try await guarded { try await api.decideApproval(secret: secret, id: request.id, number: number) }
            if decision.status == "approved" { return .approved }
            return decision.reason == "wrong_number" ? .wrongNumber : .denied
        } catch let failure as CloudAPI.Failure where failure.code == "request_expired" || failure.code == "not_found" {
            return .gone
        }
    }

    /// Hides `request` without answering it.
    func dismiss(_ request: CloudAPI.SignInRequest) {
        if pending?.id == request.id { pending = nil }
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

    /// Runs a call, turning approving off if Cloud no longer knows this device or the session ended.
    private func guarded<T>(_ call: () async throws -> T) async throws -> T {
        do {
            return try await call()
        } catch let failure as CloudAPI.Failure where failure.code == "not_an_approver" || failure.code == "unauthorized" {
            let signedOut = await api.email == nil
            if failure.code == "not_an_approver" || signedOut { clearLocal() }
            throw failure
        }
    }
}

/// Hands APNs registration and notification taps from UIKit to the `ApprovalStore`.
final class PushRelay: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    static let shared = PushRelay()
    weak var store: ApprovalStore?

    static func registerForPushes() {
        guard ApprovalStore.isAvailable else { return }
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
