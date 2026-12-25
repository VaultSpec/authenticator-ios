import SwiftUI
import UserNotifications

@main
struct VaultSpecApp: App {
    @UIApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @State private var vault = VaultStore()
    @State private var cloud = CloudStore()
    @State private var settings = AppSettings()

    var body: some Scene {
        WindowGroup {
            RootView()
                .font(.plex(.body))
                .environment(vault)
                .environment(cloud)
                .environment(settings)
                #if DEBUG
                .task {
                    await vault.seedDemoIfRequested()
                    DebugOptions.applyOrientation()
                }
                .preferredColorScheme(DebugOptions.colorScheme)
                #endif
        }
    }
}

/// Chooses between setup, lock and the vault, and hides the vault from the app switcher.
struct RootView: View {
    @Environment(VaultStore.self) private var vault
    @Environment(CloudStore.self) private var cloud
    @Environment(AppSettings.self) private var settings
    @Environment(\.scenePhase) private var scenePhase
    /// When the app went away (background, or behind other apps on the Mac); nil while in use.
    @State private var awaySince: Date?
    @State private var autoLock: Task<Void, Never>?
    /// The sign-in request on screen; it stays after answering so the outcome can be read.
    @State private var approving: ApprovalStore.Pending?

    var body: some View {
        ZStack {
            Backdrop()

            switch vault.state {
            case .needsSetup: SetupView().transition(.opacity)
            case .locked: LockView().transition(.opacity)
            case .unlocked: HomeView().transition(.opacity)
            }

            if hidesVault {
                PrivacyCover().transition(.opacity)
            }
        }
        // A sign-in to approve covers everything, open sheets and the lock screen included: answering needs no vault
        .background {
            ApprovalPresenter(pending: approving, cloud: cloud, colorScheme: approvalColorScheme) {
                // Another request may have come in while this one's outcome was on screen
                approving = cloud.approvals.pending
            }
        }
        // `initial`: opening the app from a notification can find the request before this view exists
        .onChange(of: cloud.approvals.pending, initial: true) { _, request in
            if let request, approving == nil { approving = request }
        }
        // How setting up approvals from a scanned VaultSpec Pass code went
        .alert(cloud.approvals.notice ?? "", isPresented: Binding(
            get: { cloud.approvals.notice != nil },
            set: { if !$0 { cloud.approvals.notice = nil } }
        )) {
            Button("OK", role: .cancel) {}
        }
        .animation(.smooth(duration: 0.35), value: vault.state)
        .animation(.easeInOut(duration: 0.2), value: scenePhase)
        .onChange(of: scenePhase) { _, phase in
            handleAutoLock(phase)
            // Look for a sign-in waiting on this device whenever the app comes to the front
            if phase == .active, cloud.approvals.hasApprovers { Task { await cloud.approvals.refresh() } }
            // Pick up accounts added or deleted on other devices
            if phase == .active, cloud.isSyncEnabled { Task { try? await cloud.sync(vault) } }
        }
        // Back up (and sync, with Auto-Sync on) after every change; on unlock, sync or retry a failed backup
        .onChange(of: vault.revision) {
            cloud.scheduleBackup(vault)
        }
        .onChange(of: vault.state) { _, state in
            if state == .unlocked, cloud.isSyncEnabled || cloud.isPending { Task { try? await cloud.sync(vault) } }
        }
        // With Auto-Sync on, keep checking for changes made on other devices while the vault is open
        .task(id: vault.state == .unlocked && cloud.isSyncEnabled) {
            guard vault.state == .unlocked, cloud.isSyncEnabled else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled else { return }
                if scenePhase != .background { try? await cloud.sync(vault) }
            }
        }
        #if targetEnvironment(macCatalyst)
        .task {
            for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
                scene.sizeRestrictions?.minimumSize = CGSize(width: 440, height: 600)
            }
        }
        #endif
    }

    /// Locks once the app has been away for the Auto-Lock time. A timer covers a Mac app left
    /// running behind other windows; the check on return covers an iPhone app suspended in the
    /// background, where timers don't run.
    private func handleAutoLock(_ phase: ScenePhase) {
        #if targetEnvironment(macCatalyst)
        let away = phase != .active
        #else
        let away = phase == .background
        #endif
        let limit = settings.autoLockSeconds
        if away {
            guard awaySince == nil else { return }
            awaySince = .now
            if limit == 0 {
                vault.lock()
            } else {
                autoLock = Task {
                    try? await Task.sleep(for: .seconds(limit))
                    if !Task.isCancelled { vault.lock() }
                }
            }
        } else if phase == .active {
            autoLock?.cancel()
            autoLock = nil
            if let since = awaySince, Date.now.timeIntervalSince(since) >= Double(limit) { vault.lock() }
            awaySince = nil
        }
    }

    /// The approval's own window doesn't get the scheme set on the main one (`-colorScheme`, for screenshots).
    private var approvalColorScheme: ColorScheme? {
        #if DEBUG
        DebugOptions.colorScheme
        #else
        nil
        #endif
    }

    private var hidesVault: Bool {
        #if targetEnvironment(macCatalyst)
        // A Mac window goes inactive whenever another app is in front, which is exactly when
        // people paste a code, so only cover it once the window is hidden or minimised.
        scenePhase == .background
        #else
        scenePhase != .active
        #endif
    }
}

/// Routes push registration and notification taps to the approval store.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = PushRelay.shared
        PassFont.styleUIKitControls()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        PushRelay.shared.application(application, didRegisterForRemoteNotificationsWithDeviceToken: deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        PushRelay.shared.application(application, didFailToRegisterForRemoteNotificationsWithError: error)
    }
}

/// Covers the screen when the app is inactive so codes don't appear in the app switcher.
private struct PrivacyCover: View {
    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial).ignoresSafeArea()
            LogoMark().frame(width: 72, height: 72)
        }
    }
}

#if DEBUG
/// Launch arguments for screenshots: `-colorScheme dark|light` and `-orientation landscape`.
private enum DebugOptions {
    static func applyOrientation() {
        #if targetEnvironment(macCatalyst)
        // `-windowSize 1280x800` pins the window size, for App Store screenshots
        let parts = UserDefaults.standard.string(forKey: "windowSize")?.split(separator: "x").compactMap { Double($0) } ?? []
        guard parts.count == 2 else { return }
        let size = CGSize(width: parts[0], height: parts[1])
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            scene.sizeRestrictions?.minimumSize = size
            scene.sizeRestrictions?.maximumSize = size
        }
        #else
        guard UserDefaults.standard.string(forKey: "orientation") == "landscape" else { return }
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight))
        }
        #endif
    }

    static var colorScheme: ColorScheme? {
        switch UserDefaults.standard.string(forKey: "colorScheme") {
        case "dark": .dark
        case "light": .light
        default: nil
        }
    }
}
#endif
