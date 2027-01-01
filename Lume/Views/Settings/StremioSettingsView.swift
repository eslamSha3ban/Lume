//
//  StremioSettingsView.swift
//  Lume
//
//  Settings page for the Stremio account: sign in, sync now, disconnect.
//

#if !os(tvOS)

    import SwiftData
    import SwiftUI

    struct StremioSettingsView: View {
        @State private var stremio = StremioSync.shared
        @Environment(\.modelContext) private var modelContext
        @State private var email = ""
        @State private var password = ""

        var body: some View {
            List {
                if stremio.isConnected {
                    connected
                } else {
                    signIn
                }
            }
            .platformNavigationTitle("Stremio")
        }

        private var signIn: some View {
            Section {
                TextField("Email", text: $email)
                #if os(iOS)
                    .keyboardType(.emailAddress)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                #endif
                    .autocorrectionDisabled()
                SecureField("Password", text: $password)
                    .textContentType(.password)
                Button {
                    Task {
                        await stremio.signIn(email: email, password: password, container: modelContext.container)
                        guard stremio.isConnected else { return }
                        password = ""
                        await stremio.syncNow()
                    }
                } label: {
                    Label("Sign In", systemImage: "link")
                }
                .disabled(stremio.isBusy || email.isEmpty || password.isEmpty)
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Syncs favorites and Continue Watching with your Stremio account.")
                    if let status = stremio.status {
                        Text(verbatim: status).foregroundStyle(.red)
                    }
                }
            }
        }

        private var connected: some View {
            Section {
                if let email = stremio.email {
                    Text(verbatim: email)
                }
                Button {
                    Task { await stremio.syncNow() }
                } label: {
                    HStack {
                        Label("Sync Now", systemImage: "arrow.trianglehead.2.clockwise.rotate.90")
                        if stremio.isBusy {
                            Spacer()
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                .disabled(stremio.isBusy)
                Button(role: .destructive) {
                    stremio.signOut()
                } label: {
                    Label("Disconnect", systemImage: "xmark.circle")
                }
            } footer: {
                if let status = stremio.status {
                    Text(verbatim: status)
                }
            }
        }
    }

#endif
