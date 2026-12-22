import SwiftUI
import VaultSpecAccount

/// Signs in to, or creates, a VaultSpec account.
///
/// With version 2 accounts on, new accounts take a username, sign-in proves the password with OPAQUE (no emailed code),
/// and a forgotten password is reset with the recovery key. Older (email) accounts sign in with an emailed code and
/// move to version 2 right after.
struct CloudSignInView: View {
    @Environment(CloudStore.self) private var cloud
    @Environment(\.dismiss) private var dismiss
    var onSignedIn: () -> Void = {}

    private enum Mode: String, CaseIterable { case signIn = "Sign In", create = "Create Account" }
    private enum Step { case credentials, code, reset, recover, kit }
    private enum Field { case email, password, confirm, code, resetCode, newPassword, recoveryKey }

    @State private var mode = Mode.signIn
    @State private var step = Step.credentials
    @State private var email = ""
    @State private var password = ""
    @State private var code = ""
    @State private var resetCode = ""
    @State private var newPassword = ""
    @State private var working = false
    @State private var error: String?
    @State private var notice: String?
    @FocusState private var focused: Field?

    /// Cloud has version 2 accounts on.
    @State private var v2 = false
    @State private var domain = accountDomains[0]
    @State private var confirm = ""
    @State private var nameAvailable: Bool?
    @State private var nameNote: String?
    @State private var recoveryKeyInput = ""
    @State private var recoveryCodeSent = false
    /// The account's new recovery key, shown once.
    @State private var recoveryKey: String?
    @State private var keySaved = false

    private var trimmedEmail: String { email.trimmingCharacters(in: .whitespaces).lowercased() }
    private var usernames: Bool { v2 && mode == .create }

    var body: some View {
        NavigationStack {
            Form {
                switch step {
                case .credentials: credentials
                case .code: codeEntry
                case .reset: resetEntry
                case .recover: recoverEntry
                case .kit: kitEntry
                }

                if let error {
                    Section { Text(error).foregroundStyle(.red) }
                }
                if let notice {
                    Section { Text(notice).foregroundStyle(.secondary) }
                }
            }
            .scrollContentBackground(.hidden)
            .background { Backdrop() }
            .navigationTitle("VaultSpec Cloud")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if step != .kit {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() }
                    }
                }
            }
            .interactiveDismissDisabled(step == .kit)
            .animation(.smooth, value: step)
            .onAppear { focused = .email }
            .task { v2 = await cloud.accountsV2() }
            .task(id: "\(mode)\(trimmedEmail)\(v2)") { await checkName() }
        }
    }

    @ViewBuilder
    private var credentials: some View {
        Section {
            Picker("Mode", selection: $mode) {
                ForEach(Mode.allCases, id: \.self) { Text($0.rawValue) }
            }
            .pickerStyle(.segmented)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
        }

        Section {
            TextField(usernames ? "Username" : (v2 && mode == .signIn ? "Username or email" : "Email"), text: $email)
                .textContentType(.username)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focused, equals: .email)
                .submitLabel(.next)
                .onSubmit { focused = .password }
            if usernames {
                Picker("Address", selection: $domain) {
                    ForEach(accountDomains, id: \.self) { Text("@\($0)") }
                }
            }
            SecureField("Account password", text: $password)
                .textContentType(mode == .create ? .newPassword : .password)
                .focused($focused, equals: .password)
                .submitLabel(usernames ? .next : .continue)
                .onSubmit { if usernames { focused = .confirm } else { submitCredentials() } }
            if usernames {
                SecureField("Confirm account password", text: $confirm)
                    .textContentType(.newPassword)
                    .focused($focused, equals: .confirm)
                    .submitLabel(.continue)
                    .onSubmit(submitCredentials)
            }
        } header: {
            if usernames, let nameNote {
                Text(nameNote)
                    .textCase(nil)
                    .foregroundStyle(nameAvailable == true ? Color.secondary : Color.red)
            }
        } footer: {
            if usernames {
                Text("One VaultSpec account for Authenticator, Pass and what comes next. Your keys are made on this device and your account password never leaves it. Your vault password is separate: it encrypts your backups.")
            } else if mode == .create {
                Text("Your account password signs you in. Your vault password is separate: it encrypts your backups and never leaves this device.")
            } else if !v2 {
                Text("We'll email you a 6-digit code to finish signing in.")
            }
        }

        Section {
            primaryButton(mode == .create ? "Create Account" : "Continue", action: submitCredentials)
                .disabled(trimmedEmail.isEmpty || password.isEmpty || (usernames && (nameAvailable != true || confirm.isEmpty)))
        }

        if mode == .signIn {
            Section {
                Button("Forgot Account Password?", action: forgotPassword)
                    .disabled(trimmedEmail.isEmpty || working)
            }
        }
    }

    @ViewBuilder
    private var codeEntry: some View {
        Section {
            TextField("6-digit code", text: $code)
                .textContentType(.oneTimeCode)
                .keyboardType(.numberPad)
                .font(.title2.monospacedDigit())
                .focused($focused, equals: .code)
                .onChange(of: code) { _, value in
                    code = String(value.filter(\.isNumber).prefix(6))
                    if code.count == 6 { verify() }
                }
        } header: {
            Text("Check your email")
        } footer: {
            Text("We sent a code to \(trimmedEmail). It expires in a few minutes.")
        }

        Section {
            primaryButton("Verify", action: verify)
                .disabled(code.count != 6)
        }

        Section {
            Button("Send a New Code", systemImage: "arrow.clockwise", action: resendCode)
                .disabled(working)
            Button("Use a Different Email", systemImage: "chevron.backward") {
                step = .credentials
                code = ""
                error = nil
            }
        }
    }

    /// Forgot the account password: the emailed code and a new password. Nothing changes without the code.
    @ViewBuilder
    private var resetEntry: some View {
        Section {
            TextField("6-digit code", text: $resetCode)
                .textContentType(.oneTimeCode)
                .keyboardType(.numberPad)
                .font(.title2.monospacedDigit())
                .focused($focused, equals: .resetCode)
                .onChange(of: resetCode) { _, value in resetCode = String(value.filter(\.isNumber).prefix(6)) }
            SecureField("New account password", text: $newPassword)
                .textContentType(.newPassword)
                .focused($focused, equals: .newPassword)
                .submitLabel(.done)
                .onSubmit(resetPassword)
        } header: {
            Text("New account password")
        } footer: {
            Text("If \(trimmedEmail) has an account, we sent it a 6-digit code. Changing the password signs out every device. Your vault password stays the same: it never leaves your devices, so it can't be reset.")
        }

        Section {
            primaryButton("Change Password", action: resetPassword)
                .disabled(resetCode.count != 6 || newPassword.count < 8)
        }

        Section {
            Button("Send a New Code", systemImage: "arrow.clockwise", action: forgotPassword)
                .disabled(working)
            Button("Back to Sign In", systemImage: "chevron.backward") {
                step = .credentials
                resetCode = ""
                newPassword = ""
                error = nil
            }
        }
    }

    /// Forgot the password of a version 2 account: the recovery key, then a new password.
    @ViewBuilder
    private var recoverEntry: some View {
        Section {
            TextField("Username", text: $email)
                .textContentType(.username)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("Recovery key", text: $recoveryKeyInput, axis: .vertical)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .font(.body.monospaced())
                .focused($focused, equals: .recoveryKey)
            if recoveryCodeSent {
                TextField("Code from your recovery email", text: $resetCode)
                    .textContentType(.oneTimeCode)
                    .keyboardType(.numberPad)
                    .onChange(of: resetCode) { _, value in resetCode = String(value.filter(\.isNumber).prefix(6)) }
            }
            SecureField("New account password", text: $newPassword)
                .textContentType(.newPassword)
                .focused($focused, equals: .newPassword)
            SecureField("Confirm new password", text: $confirm)
                .textContentType(.newPassword)
                .submitLabel(.done)
                .onSubmit(recover)
        } header: {
            Text("Recover your account")
        } footer: {
            Text("Use the recovery key you saved when you made your account. Choosing a new password signs out every device. Your vault password stays the same: it never leaves your devices, so it can't be reset.")
        }

        Section {
            primaryButton("Recover Account", action: recover)
                .disabled(trimmedEmail.isEmpty || recoveryKeyInput.isEmpty || newPassword.isEmpty || (recoveryCodeSent && resetCode.count != 6))
        }

        Section {
            Button("Back to Sign In", systemImage: "chevron.backward") {
                step = .credentials
                newPassword = ""
                confirm = ""
                resetCode = ""
                recoveryCodeSent = false
                error = nil
            }
        }
    }

    /// Shown once: the only way back into the account if the password is forgotten.
    @ViewBuilder
    private var kitEntry: some View {
        let key = recoveryKey ?? ""
        Section {
            Text(key)
                .font(.title3.monospaced())
                .textSelection(.enabled)
                .padding(.vertical, 4)
            Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = key }
            ShareLink(item: "VaultSpec account recovery key for \(trimmedEmail)\n\(key)") {
                Label("Save or Share", systemImage: "square.and.arrow.up")
            }
        } header: {
            Text("Save your recovery key")
        } footer: {
            Text("If you forget your account password, this key is the only way back into your VaultSpec account. VaultSpec never sees it and can't recover your account for you.")
        }

        Section {
            Toggle("I've stored it somewhere safe, away from this device", isOn: $keySaved)
        }

        Section {
            primaryButton("Continue") {
                recoveryKey = nil
                onSignedIn()
                dismiss()
            }
            .disabled(!keySaved)
        }
    }

    private func primaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if working { ProgressView() } else { Text(title).fontWeight(.semibold) }
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
        .buttonStyle(.glassProminent)
        .keyboardShortcut(.defaultAction)
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets())
    }

    private func submitCredentials() {
        guard !trimmedEmail.isEmpty, !password.isEmpty else { return }
        if usernames {
            guard password.count >= 10 else {
                error = "Use at least 10 characters for the account password."
                return
            }
            guard password == confirm else {
                error = "The passwords don't match."
                return
            }
            run {
                recoveryKey = try await cloud.createAccount(name: trimmedEmail, domain: domain, password: password)
                password = ""
                confirm = ""
                step = .kit
            }
            return
        }
        if v2, mode == .signIn {
            run {
                // Version 2 accounts sign in with OPAQUE; older (email) accounts with an emailed code
                if try await cloud.signInV2(name: trimmedEmail, password: password) {
                    onSignedIn()
                    dismiss()
                    return
                }
                guard trimmedEmail.contains("@") else {
                    throw CloudAPI.Failure(code: "invalid_credentials", message: "Wrong username or password.")
                }
                try await cloud.requestCode(email: trimmedEmail, password: password)
                step = .code
                focused = .code
            }
            return
        }
        if mode == .create, password.count < 8 {
            error = "Use at least 8 characters for the account password."
            return
        }
        run {
            if mode == .create {
                try await cloud.register(email: trimmedEmail, password: password)
            } else {
                try await cloud.requestCode(email: trimmedEmail, password: password)
            }
            step = .code
            focused = .code
        }
    }

    private func resendCode() {
        run {
            try await cloud.requestCode(email: trimmedEmail, password: password)
            notice = "A new code is on its way."
        }
    }

    private func verify() {
        guard code.count == 6, !working else { return }
        run {
            try await cloud.verify(email: trimmedEmail, password: password, code: code)
            // With version 2 on, the account moves to it now, with the password just checked
            if let key = try? await cloud.upgradeIfAvailable(password: password) {
                recoveryKey = key
                step = .kit
                return
            }
            onSignedIn()
            dismiss()
        } onError: {
            code = ""
        }
    }

    private func forgotPassword() {
        if v2, step == .credentials, !isOutsideEmail(trimmedEmail) {
            step = .recover
            newPassword = ""
            confirm = ""
            recoveryCodeSent = false
            error = nil
            focused = .recoveryKey
            return
        }
        run {
            try await cloud.forgotPassword(email: trimmedEmail)
            if step == .reset {
                notice = "A new code is on its way."
            } else {
                step = .reset
                focused = .resetCode
            }
        }
    }

    private func resetPassword() {
        guard resetCode.count == 6, !working else { return }
        guard newPassword.count >= 8 else {
            error = "Use at least 8 characters for the account password."
            return
        }
        run {
            try await cloud.resetPassword(email: trimmedEmail, code: resetCode, newPassword: newPassword)
            step = .credentials
            password = ""
            resetCode = ""
            newPassword = ""
            mode = .signIn
            notice = "Password changed. Sign in with your new password."
            focused = .password
        }
    }

    private func recover() {
        guard !working else { return }
        guard newPassword.count >= 10 else {
            error = "Use at least 10 characters for the account password."
            return
        }
        guard newPassword == confirm else {
            error = "The passwords don't match."
            return
        }
        run {
            switch try await cloud.startRecovery(name: trimmedEmail, recoveryKey: recoveryKeyInput, code: recoveryCodeSent ? resetCode : nil) {
            case .codeSent:
                recoveryCodeSent = true
                resetCode = ""
                notice = "We sent a code to your recovery email."
            case .verified(let verified):
                try await cloud.finishRecovery(verified, newPassword: newPassword)
                onSignedIn()
                dismiss()
            }
        }
    }

    private func isOutsideEmail(_ value: String) -> Bool {
        guard let at = value.lastIndex(of: "@") else { return false }
        return !accountDomains.contains(String(value[value.index(after: at)...]))
    }

    /// Version 2 sign-up: whether the username can be taken, checked as it's typed.
    private func checkName() async {
        nameAvailable = nil
        nameNote = nil
        guard usernames, !trimmedEmail.isEmpty else { return }
        try? await Task.sleep(for: .milliseconds(400))
        guard !Task.isCancelled, let status = try? await cloud.checkName(trimmedEmail), !Task.isCancelled else { return }
        switch status {
        case .available(let name):
            nameAvailable = true
            nameNote = "\(name)@\(domain) is yours to take."
        case .taken:
            nameAvailable = false
            nameNote = "That name is taken."
        case .unavailable(let problem):
            nameAvailable = false
            nameNote = Self.nameProblems[problem] ?? "That name isn't available."
        }
    }

    private static let nameProblems = [
        "too_short": "Use at least 3 characters.",
        "too_long": "Use 40 characters or fewer.",
        "bad_character": "Use letters, numbers, dots, dashes and underscores.",
        "bad_start": "Start with a letter or number.",
        "bad_end": "End with a letter or number.",
        "double_separator": "Don't put two dots, dashes or underscores together.",
        "reserved": "That name isn't available.",
    ]

    private func run(_ work: @escaping () async throws -> Void, onError: @escaping () -> Void = {}) {
        working = true
        error = nil
        notice = nil
        Task {
            do {
                try await work()
            } catch {
                self.error = error.localizedDescription
                onError()
            }
            working = false
        }
    }
}
