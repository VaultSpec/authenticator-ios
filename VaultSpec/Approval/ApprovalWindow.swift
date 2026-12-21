import SwiftUI
import UIKit

/// Shows `ApproveSignInView` in a window of its own, above the whole app.
///
/// A `fullScreenCover` on the root view waits until any open sheet (Settings, Add Account…) is
/// closed, and a request can expire in that time. Put this behind the root view and set `pending`.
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
    private(set) var overlay: UIWindow?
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
        if content != nil, overlay == nil { apply() }
    }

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
}
