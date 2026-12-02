import SwiftUI

/// "Sign in to <app>?" with three numbers. Picking the number the other device shows (after Face ID,
/// Touch ID or the passcode) approves the sign-in; any other number, or Deny, turns it down.
struct ApproveSignInView: View {
    let pending: ApprovalStore.Pending
    private var request: CloudAPI.SignInRequest { pending.request }
    @Environment(CloudStore.self) private var cloud
    @Environment(\.dismiss) private var dismiss
    @State private var outcome: ApprovalStore.Outcome?
    @State private var working = false
    @State private var error: String?

    private var expiresAt: Date { ApprovalStore.date(request.expiresAt) ?? .now }

    var body: some View {
        ZStack {
            Backdrop()
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let left = max(0, Int(expiresAt.timeIntervalSince(context.date).rounded(.up)))
                VStack(spacing: 22) {
                    if let outcome {
                        result(outcome)
                    } else if left == 0 {
                        message(symbol: "timer", tint: .secondary, title: "Request Expired",
                                text: "Start signing in again on the other device to get a new request.")
                        closeButton("Close")
                    } else {
                        ask(secondsLeft: left)
                    }
                }
                .padding(24)
                .frame(maxWidth: 480)
            }
        }
        .interactiveDismissDisabled(outcome == nil)
    }

    @ViewBuilder
    private func ask(secondsLeft: Int) -> some View {
        message(symbol: "checkmark.shield", tint: .accentColor, title: "Sign in to \(request.app)?",
                text: "\(pending.label)\n\nTap the number shown on the screen you're signing in on. If you aren't signing in, tap Deny.")
        HStack(spacing: 14) {
            ForEach(request.choices, id: \.self) { number in
                Button { answer(number) } label: {
                    Text("\(number)")
                        .font(.system(size: 40, weight: .semibold, design: .rounded).monospacedDigit())
                        .frame(maxWidth: .infinity, minHeight: 96)
                }
                .buttonStyle(.glass)
                .accessibilityLabel("Number \(number)")
                .disabled(working)
            }
        }
        Text("Expires in \(secondsLeft / 60):\(String(format: "%02d", secondsLeft % 60))")
            .font(.callout.monospacedDigit())
            .foregroundStyle(.secondary)
        if let error {
            Text(error).font(.callout).foregroundStyle(.red).multilineTextAlignment(.center)
        }
        Button(role: .destructive) { answer(nil) } label: {
            Group {
                if working { ProgressView() } else { Text("Deny").fontWeight(.semibold) }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
        .buttonStyle(.glass)
        .disabled(working)
    }

    @ViewBuilder
    private func result(_ outcome: ApprovalStore.Outcome) -> some View {
        switch outcome {
        case .approved:
            message(symbol: "checkmark.circle.fill", tint: .green, title: "Sign-in Approved",
                    text: "You can go back to the other device.")
        case .denied:
            message(symbol: "xmark.circle.fill", tint: .red, title: "Sign-in Denied",
                    text: "Nobody was signed in. If it wasn't you, change your VaultSpec account password.")
        case .wrongNumber:
            message(symbol: "xmark.circle.fill", tint: .red, title: "Wrong Number",
                    text: "That didn't match the number on the other device, so the sign-in was denied. Start again there to get a new request.")
        case .gone:
            message(symbol: "timer", tint: .secondary, title: "Request No Longer Open",
                    text: "It expired or was already answered.")
        }
        closeButton("Done")
    }

    private func message(symbol: String, tint: Color, title: String, text: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 52, weight: .medium)).foregroundStyle(tint)
            Text(title).font(.title.weight(.bold)).multilineTextAlignment(.center)
            Text(text).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func closeButton(_ title: String) -> some View {
        Button {
            cloud.approvals.dismiss(pending)
            dismiss()
        } label: {
            Text(title).fontWeight(.semibold).frame(maxWidth: .infinity).padding(.vertical, 8)
        }
        .buttonStyle(.glassProminent)
    }

    private func answer(_ number: Int?) {
        guard !working else { return }
        error = nil
        Task {
            if number != nil {
                // Approving needs the owner; denying doesn't
                do { try await ApprovalStore.confirmOwner() } catch { return }
            }
            working = true
            defer { working = false }
            do {
                let result = try await cloud.approvals.answer(pending, number: number)
                outcome = result
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
