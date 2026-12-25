import SwiftUI
import UIKit

/// Shows `ApproveSignInView` in a window of its own, above the whole app.
///
/// A `fullScreenCover` on the root view waits until any open sheet (Settings, Add Account…) is
/// closed, and a request can expire in that time. On the Mac, where a sheet is a window in front of
/// the app's own, it's a sheet over the frontmost one instead. Put this behind the root view and set
/// `pending`.
struct ApprovalPresenter: UIViewRepresentable {
    var pending: ApprovalStore.Pending?
    var cloud: CloudStore
    var colorScheme: ColorScheme?
    var onClose: () -> Void

    func makeUIView(context: Context) -> ApprovalAnchor { ApprovalAnchor() }

    func updateUIView(_ anchor: ApprovalAnchor, context: Context) {
        anchor.show(id: pending?.id, content: pending.map { pending in
            AnyView(
                ApproveSignInView(pending: pending, onClose: onClose)
                    // A new request starts afresh, without the last one's outcome
                    .id(pending.id)
                    .environment(cloud)
                    .font(.plex(.body))
                    .preferredColorScheme(colorScheme)
            )
        })
    }

    static func dismantleUIView(_ anchor: ApprovalAnchor, coordinator: ()) {
        anchor.show(id: nil, content: nil)
    }
}

/// An empty view that knows which scene the app's window is in, and owns the window above it.
final class ApprovalAnchor: UIView {
    #if targetEnvironment(macCatalyst)
    private(set) var sheet: ApprovalSheet?
    #else
    private(set) var overlay: UIWindow?
    #endif
    private var shownID: String?
    private var content: AnyView?

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Shows `content`, or takes the window away when nil. Only a change of `id` does anything.
    func show(id: String?, content: AnyView?) {
        guard id != shownID else { return }
        shownID = id
        self.content = content
        apply()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // A request can be set before the view is in a window
        if content != nil { apply() }
    }

    #if targetEnvironment(macCatalyst)
    private func apply() {
        guard let content else {
            sheet?.presentingViewController?.dismiss(animated: true)
            sheet = nil
            return
        }
        if let sheet {
            sheet.rootView = content
            return
        }
        guard var front = window?.rootViewController else { return }
        while let next = front.presentedViewController, !next.isBeingDismissed { front = next }
        let sheet = ApprovalSheet(rootView: content)
        sheet.modalPresentationStyle = .formSheet
        sheet.preferredContentSize = CGSize(width: 480, height: 520)
        sheet.isModalInPresentation = true
        // Locking the vault closes the sheets under this one, and this one with them: show it again
        sheet.onGone = { [weak self, weak sheet] in
            guard let self, let sheet, self.sheet === sheet else { return }
            self.sheet = nil
            self.apply()
        }
        self.sheet = sheet
        front.present(sheet, animated: true)
    }
    #else
    private func apply() {
        guard let content else { return hide() }
        if let host = overlay?.rootViewController as? UIHostingController<AnyView> {
            host.rootView = content
            return
        }
        guard let scene = window?.windowScene else { return }
        // Put the keyboard away: it would cover the numbers
        scene.windows.forEach { $0.endEditing(true) }

        let host = UIHostingController(rootView: content)
        host.view.backgroundColor = .clear
        host.view.accessibilityViewIsModal = true
        let overlay = UIWindow(windowScene: scene)
        // Above sheets and alerts
        overlay.windowLevel = .alert + 1
        overlay.rootViewController = host
        overlay.alpha = 0
        overlay.makeKeyAndVisible()
        self.overlay = overlay
        UIView.animate(withDuration: 0.25) { overlay.alpha = 1 }
        UIAccessibility.post(notification: .screenChanged, argument: host.view)
    }

    private func hide() {
        guard let overlay else { return }
        self.overlay = nil
        window?.makeKey()
        UIView.animate(withDuration: 0.25) { overlay.alpha = 0 } completion: { _ in
            overlay.isHidden = true
            overlay.windowScene = nil
        }
    }
    #endif
}

#if targetEnvironment(macCatalyst)
final class ApprovalSheet: UIHostingController<AnyView> {
    var onGone: (() -> Void)?

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if presentingViewController == nil { onGone?() }
    }
}
#endif
