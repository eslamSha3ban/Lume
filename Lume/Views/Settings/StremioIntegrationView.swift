//
//  StremioIntegrationView.swift
//  Lume
//
//  The iOS/macOS/visionOS Stremio integration screen, in the shape the other
//  Connected Services screens use: the sign-in form while signed out, the
//  connected account and its actions once signed in.
//
//  Stremio is the one provider that signs in with the account's own email and
//  password rather than a device-code OAuth flow, so this screen carries the
//  only credential fields in Connected Services. The password is used once and
//  dropped; the auth key it returns lives in the keychain.
//

#if !os(tvOS)

    import SwiftData
    import SwiftUI

    struct StremioIntegrationView: View {
        @State private var stremio = StremioService.shared
        @Environment(\.modelContext) private var modelContext
        @State private var email = ""
        @State private var password = ""

        var body: some View {
            List {
                if stremio.isConnected {
                    connectedSection
                } else {
                    connectSection
                }
            }
            .platformNavigationTitle("Stremio")
        }

        private var canSignIn: Bool {
            !stremio.isSigningIn
                && !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !password.isEmpty
        }

        // MARK: - Connect

        private var connectSection: some View {
            Section {
                TextField("Email", text: $email)
                    .modifier(StremioCredentialFieldStyle())

                SecureField("Password", text: $password)
                    .textContentType(.password)

                Button {
                    Task { await signIn() }
                } label: {
                    HStack {
                        Label("Sign In", systemImage: "link")
                        if stremio.isSigningIn {
                            Spacer()
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                }
                .disabled(!canSignIn)
            } header: {
                Text("Stremio")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Sign in with your Stremio account to sync your library both ways: a title you favorite in Lume appears in your Stremio library, and one in your Stremio library appears here.")
                    if let error = stremio.connectionError {
                        Text(error)
                            .foregroundStyle(.red)
                    }
                }
            }
        }

        // MARK: - Connected

        private var connectedSection: some View {
            Section {
                HStack(spacing: 12) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Connected")
                        if let email = stremio.email {
                            Text(verbatim: email)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                }

                Button {
                    Task { await stremio.sync(container: modelContext.container) }
                } label: {
                    HStack {
                        Label("Sync Library Now", systemImage: "arrow.trianglehead.2.clockwise.rotate.90.circle")
                        if stremio.isSyncing {
                            Spacer()
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                }
                .disabled(stremio.isSyncing)

                Button(role: .destructive) {
                    stremio.signOut()
                } label: {
                    Label("Disconnect", systemImage: "link.badge.plus")
                }
            } header: {
                Text("Stremio")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Your Stremio library and your favorites here stay in step. Removing a title on either side removes it on the other.")
                    syncStatus
                }
            }
        }

        @ViewBuilder
        private var syncStatus: some View {
            if let summary = stremio.lastSync {
                if summary.failed {
                    Text("Couldn't sync with Stremio. Please try again.")
                        .foregroundStyle(.red)
                } else if summary.changedNothing {
                    Text("Your library is up to date.")
                        .foregroundStyle(.green)
                } else {
                    Text(verbatim: Self.describe(summary))
                        .foregroundStyle(.green)
                }
            }
        }

        private static func describe(_ summary: StremioSyncSummary) -> String {
            var parts: [String] = []
            if summary.pulled > 0 {
                parts.append("\(summary.pulled) added from Stremio")
            }
            if summary.pushed > 0 {
                parts.append("\(summary.pushed) sent to Stremio")
            }
            if summary.removedLocally > 0 {
                parts.append("\(summary.removedLocally) removed here")
            }
            if summary.removedRemotely > 0 {
                parts.append("\(summary.removedRemotely) removed in Stremio")
            }
            return parts.joined(separator: ", ") + "."
        }

        private func signIn() async {
            let connected = await stremio.signIn(email: email, password: password)
            guard connected else { return }
            password = ""
            // Start the background merge now, so a first sign-in does not have
            // to wait for the next app launch.
            stremio.beginAutomaticSync(container: modelContext.container)
            await stremio.sync(container: modelContext.container)
        }
    }

    /// The two credential fields need the same keyboard and autocorrection
    /// treatment on iOS/iPadOS; macOS has neither modifier.
    private struct StremioCredentialFieldStyle: ViewModifier {
        func body(content: Content) -> some View {
            #if os(iOS)
                content
                    .keyboardType(.emailAddress)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            #else
                content
            #endif
        }
    }

#endif
