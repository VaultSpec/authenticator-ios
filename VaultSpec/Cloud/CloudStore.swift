import CryptoKit
import Foundation
import Observation
import UIKit

/// Encrypted backups in the user's VaultSpec account.
///
/// Backups are encrypted with a key derived from the vault password, so the server only ever
/// stores ciphertext. The password itself is not kept: the derived key and its salt are stored in
/// the Keychain, which lets automatic backups run after a Face ID / Touch ID unlock. Changing the
/// vault password derives a new key, and the server then drops every backup made with the old one.
///
/// Every device with backup on also syncs through the newest backup: before uploading, and when the app comes to
/// the front, it fetches that backup and merges it with its own accounts (see `merge`), so an account added or
/// deleted on one device reaches the others.
@Observable
final class CloudStore {
    nonisolated enum CloudError: LocalizedError {
        /// The account already holds backups from another vault; uploading would replace them.
        case existingBackup
        case notEnabled
        case vaultLocked
        /// The newest backup was made with another vault password, so this device can't read it.
        case otherPassword

        var errorDescription: String? {
            switch self {
            case .existingBackup: "This account already has a cloud backup made with a different vault password."
            case .notEnabled: "Cloud backup is off."
            case .vaultLocked: "Unlock the vault first."
            case .otherPassword: "The vault password was changed on another device. Turn Cloud Backup off and on again with the new password to keep syncing."
            }
        }
    }

    private let api: CloudAPI
    /// Approving sign-ins to VaultSpec Pass from this device, with the same account.
    let approvals: ApprovalStore
    private(set) var email: String?
    private(set) var isEnabled: Bool
    private(set) var lastBackupAt: Date?
    /// A backup failed (usually offline) and will be retried on the next change or unlock.
    private(set) var isPending: Bool
    private(set) var isUploading = false
    private(set) var lastError: String?

    private var autoBackupTask: Task<Void, Never>?
    private var syncing: Task<Void, Never>?
    private let defaults: UserDefaults

    private static let enabledFlag = "cloud.enabled"
    private static let pendingFlag = "cloud.pending"
    private static let lastBackupKey = "cloud.lastBackupAt"
    /// The newest backup this device has merged or made; a different one means another device changed the vault.
    private static let seenBackupKey = "cloud.seenBackupId"
    /// Keyed hashes of the accounts as they were after the last sync, to tell an account deleted on one side
    /// from one added on the other. Never the accounts themselves.
    private static let syncBaseKey = "cloud.syncBase"

    var isSignedIn: Bool { email != nil }

    init(api: CloudAPI = CloudAPI(), defaults: UserDefaults = .standard) {
        self.api = api
        self.defaults = defaults
        approvals = ApprovalStore(api: api)
        isEnabled = defaults.bool(forKey: Self.enabledFlag) && Keychain.read(.cloudKey) != nil
        isPending = defaults.bool(forKey: Self.pendingFlag)
        lastBackupAt = defaults.object(forKey: Self.lastBackupKey) as? Date
        Task { email = await api.email }
    }

    // MARK: Account

    func register(email: String, password: String) async throws {
        try await api.register(email: email, password: password)
    }

    func requestCode(email: String, password: String) async throws {
        try await api.requestCode(email: email, password: password)
    }

    func verify(email: String, password: String, code: String) async throws {
        let session = try await api.verify(email: email, password: password, code: code)
        self.email = session.email
    }

    func forgotPassword(email: String) async throws {
        try await api.forgotPassword(email: email)
    }

    func resetPassword(email: String, code: String, newPassword: String) async throws {
        try await api.resetPassword(email: email, code: code, newPassword: newPassword)
    }

    func signOut() async {
        disable()
        await api.signOut()
        email = nil
    }

    func deleteAccount(password: String) async throws {
        try await api.deleteAccount(password: password)
        disable()
        email = nil
    }

    // MARK: Backing up

    /// Turns cloud backup on. The caller has already checked [vaultPassword] against the vault.
    ///
    /// If the account already has a backup made with the same vault password (another device of the same person),
    /// this device takes that backup's key and syncs with it. If the backup was made with a different password,
    /// throws `CloudError.existingBackup` unless [replaceExisting]: uploading would delete it.
    func enable(vaultPassword: String, vault: VaultStore, replaceExisting: Bool = false) async throws {
        if !replaceExisting, let latest = try await api.latestBackup() {
            guard let payload = try? JSONDecoder().decode(BackupPayload.self, from: Data(latest.payload.utf8)) else {
                throw CloudError.existingBackup
            }
            let p = payload.params
            let key = try await Task.detached(priority: .userInitiated) {
                try BackupFormat.deriveKey(password: vaultPassword, saltHex: p.salt, n: p.n, r: p.r, p: p.p)
            }.value
            guard (try? BackupFormat.decrypt(payload, key: key)) != nil else { throw CloudError.existingBackup }
            try Keychain.save(try JSONEncoder().encode(key), as: .cloudKey)
            defaults.removeObject(forKey: Self.seenBackupKey)
            defaults.removeObject(forKey: Self.syncBaseKey)
            setEnabled(true)
            try await sync(vault)
            return
        }
        try await storeKey(for: vaultPassword)
        setEnabled(true)
        try await upload(vault.accounts)
    }

    /// Stops backing up from this device. Backups already in the cloud stay.
    func disable() {
        autoBackupTask?.cancel()
        Keychain.delete(.cloudKey)
        setEnabled(false)
        setPending(false)
        defaults.removeObject(forKey: Self.seenBackupKey)
        defaults.removeObject(forKey: Self.syncBaseKey)
    }

    func backupNow(_ vault: VaultStore) async throws {
        guard isEnabled else { throw CloudError.notEnabled }
        autoBackupTask?.cancel()
        try await sync(vault)
    }

    /// Syncs shortly after the accounts change, so several quick edits make one upload.
    func scheduleBackup(_ vault: VaultStore) {
        guard isEnabled else { return }
        autoBackupTask?.cancel()
        autoBackupTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            try? await sync(vault)
        }
    }

    // MARK: Syncing

    /// Fetches the newest backup, merges it into the vault and uploads the result if it differs. One sync runs at
    /// a time; a call while one is running waits for it and then runs again with the latest accounts.
    func sync(_ vault: VaultStore) async throws {
        guard isEnabled, vault.state == .unlocked else { return }
        while let running = syncing { await running.value }
        var failure: Error?
        let task = Task { @MainActor in
            do { try await syncOnce(vault) } catch { failure = error }
        }
        syncing = task
        await task.value
        syncing = nil
        if let failure {
            if case CloudError.otherPassword = failure {
                lastError = failure.localizedDescription
            } else if !(failure is CloudAPI.Failure && !isEnabled) {
                setPending(true)
                lastError = failure.localizedDescription
            }
            throw failure
        }
    }

    private func syncOnce(_ vault: VaultStore) async throws {
        guard let key = storedKey else { throw CloudError.notEnabled }
        let local = vault.accounts
        let base = Set(defaults.stringArray(forKey: Self.syncBaseKey) ?? [])
        let print = { (account: Account) in Self.fingerprint(account, key: key) }

        let latest: CloudAPI.RemoteBackup?
        do {
            latest = try await api.latestBackup()
        } catch let failure as CloudAPI.Failure where failure.code == "unauthorized" {
            signedOutRemotely(failure)
            throw failure
        }

        var merged = local
        var remotePrints: Set<String>?
        if let latest, latest.id != defaults.string(forKey: Self.seenBackupKey) {
            guard latest.keyId == key.keyId else { throw CloudError.otherPassword }
            guard let payload = try? JSONDecoder().decode(BackupPayload.self, from: Data(latest.payload.utf8)) else {
                throw BackupFormat.FormatError.unreadable
            }
            let remote = try BackupFormat.decrypt(payload, key: key)
            merged = Self.merge(local: local, remote: remote, base: base, fingerprint: print)
            remotePrints = Set(remote.map(print))
        }

        if merged.map(\.identity) != local.map(\.identity) {
            // The vault changed while the backup downloaded: leave it, the change schedules another sync
            guard vault.state == .unlocked, vault.accounts.map(\.identity) == local.map(\.identity) else { return }
            try vault.replaceAccounts(merged)
        }
        if let latest { defaults.set(latest.id, forKey: Self.seenBackupKey) }

        let mergedPrints = Set(merged.map(print))
        let upToDate = latest != nil && (remotePrints.map { $0 == mergedPrints } ?? (mergedPrints == base))
        if upToDate {
            defaults.set(Array(mergedPrints), forKey: Self.syncBaseKey)
            setPending(false)
            lastError = nil
        } else {
            try await upload(merged, key: key)
            defaults.set(Array(mergedPrints), forKey: Self.syncBaseKey)
        }
    }

    /// A three-way merge by account identity. Accounts on only one side are kept when they are new since the
    /// last sync ([base]) and dropped when they were there before, which means the other side deleted them.
    /// Local order first, then accounts added elsewhere.
    nonisolated static func merge(local: [Account], remote: [Account], base: Set<String>,
                                  fingerprint: (Account) -> String) -> [Account] {
        let localIds = Set(local.map(\.identity))
        let remoteIds = Set(remote.map(\.identity))
        let kept = local.filter { remoteIds.contains($0.identity) || !base.contains(fingerprint($0)) }
        var added = Set<String>()
        let incoming = remote.filter {
            !localIds.contains($0.identity) && !base.contains(fingerprint($0)) && added.insert($0.identity).inserted
        }
        return kept + incoming
    }

    /// An account's identity hashed with the backup key, so the stored sync state reveals nothing about it.
    nonisolated static func fingerprint(_ account: Account, key: BackupFormat.Key) -> String {
        Hex.encode(Data(HMAC<SHA256>.authenticationCode(for: Data(account.identity.utf8), using: key.symmetricKey)))
    }

    private var storedKey: BackupFormat.Key? {
        Keychain.read(.cloudKey).flatMap { try? JSONDecoder().decode(BackupFormat.Key.self, from: $0) }
    }

    /// Re-keys after the vault password changed and uploads, which makes the server delete every
    /// backup made with the old password. If the upload fails it is retried later.
    func vaultPasswordChanged(to password: String, accounts: [Account]) async {
        guard isEnabled else { return }
        do {
            try await storeKey(for: password)
            try await upload(accounts)
        } catch {
            setPending(true)
        }
    }

    // MARK: Restoring

    /// The newest backup in the account, or nil if there is none.
    func fetchLatest() async throws -> (payload: BackupPayload, createdAt: Date?)? {
        guard let remote = try await api.latestBackup() else { return nil }
        guard let payload = try? JSONDecoder().decode(BackupPayload.self, from: Data(remote.payload.utf8)) else {
            throw BackupFormat.FormatError.unreadable
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return (payload, formatter.date(from: remote.createdAt))
    }

    func decrypt(_ payload: BackupPayload, vaultPassword: String) async throws -> [Account] {
        try await Task.detached(priority: .userInitiated) {
            try BackupFormat.decrypt(payload, password: vaultPassword)
        }.value
    }

    /// Keeps backing up under [vaultPassword] after a vault was restored with it, without uploading.
    func adopt(vaultPassword: String) async throws {
        try await storeKey(for: vaultPassword)
        setEnabled(true)
        defaults.removeObject(forKey: Self.seenBackupKey)
        defaults.removeObject(forKey: Self.syncBaseKey)
    }

    // MARK: Scan & Connect

    /// The text a pairing QR code carries.
    static let pairingPrefix = "vaultspec://pair/"

    /// Starts a pairing with a snapshot of [accounts]. Uses the backup key when cloud backup is on,
    /// otherwise derives one from [vaultPassword] (already checked against the vault) without keeping it.
    func startPairing(accounts: [Account], vaultPassword: String?) async throws -> (id: String, code: String) {
        let key: BackupFormat.Key
        if let stored = Keychain.read(.cloudKey), let saved = try? JSONDecoder().decode(BackupFormat.Key.self, from: stored) {
            key = saved
        } else if let vaultPassword {
            key = try await Task.detached(priority: .userInitiated) { try BackupFormat.deriveKey(password: vaultPassword) }.value
        } else {
            throw CloudError.notEnabled
        }
        let payload = try BackupFormat.encrypt(accounts, with: key)
        let pairing = try await api.startPairing(keyId: key.keyId, payload: String(decoding: try JSONEncoder().encode(payload), as: UTF8.self))
        return (pairing.id, Self.pairingPrefix + pairing.token)
    }

    /// Whether this device can show a pairing code without asking for the vault password.
    var hasBackupKey: Bool { Keychain.read(.cloudKey) != nil }

    func pairingStatus(id: String) async throws -> String {
        try await api.pairingStatus(id: id)
    }

    func cancelPairing(id: String) async {
        await api.cancelPairing(id: id)
    }

    /// The new device: claims a scanned code. Signs in to the other device's account and returns its vault.
    func claimPairing(code: String) async throws -> BackupPayload {
        let token = String(code.dropFirst(Self.pairingPrefix.count))
        let json = try await api.claimPairing(token: token)
        email = await api.email
        guard let payload = try? JSONDecoder().decode(BackupPayload.self, from: Data(json.utf8)) else {
            throw BackupFormat.FormatError.unreadable
        }
        return payload
    }

    // MARK: Private

    private func storeKey(for password: String) async throws {
        let key = try await Task.detached(priority: .userInitiated) {
            try BackupFormat.deriveKey(password: password)
        }.value
        try Keychain.save(try JSONEncoder().encode(key), as: .cloudKey)
    }

    private func upload(_ accounts: [Account]) async throws {
        guard let key = storedKey else { throw CloudError.notEnabled }
        try await upload(accounts, key: key)
        defaults.set(Array(Set(accounts.map { Self.fingerprint($0, key: key) })), forKey: Self.syncBaseKey)
    }

    private func upload(_ accounts: [Account], key: BackupFormat.Key) async throws {
        isUploading = true
        defer { isUploading = false }
        do {
            let payload = try BackupFormat.encrypt(accounts, with: key)
            let json = String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
            let made = try await api.upload(keyId: key.keyId, payload: json)
            defaults.set(made.id, forKey: Self.seenBackupKey)
            lastBackupAt = .now
            defaults.set(lastBackupAt, forKey: Self.lastBackupKey)
            setPending(false)
            lastError = nil
        } catch let failure as CloudAPI.Failure where failure.code == "unauthorized" {
            signedOutRemotely(failure)
            throw failure
        } catch {
            setPending(true)
            lastError = error.localizedDescription
            throw error
        }
    }

    /// Signed out remotely (password reset or account deleted): stop trying.
    private func signedOutRemotely(_ failure: CloudAPI.Failure) {
        disable()
        email = nil
        lastError = failure.localizedDescription
    }

    private func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        defaults.set(enabled, forKey: Self.enabledFlag)
    }

    private func setPending(_ pending: Bool) {
        isPending = pending
        defaults.set(pending, forKey: Self.pendingFlag)
    }
}
