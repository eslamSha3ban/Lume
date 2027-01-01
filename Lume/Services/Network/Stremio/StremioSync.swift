//
//  StremioSync.swift
//  Lume
//
//  Two-way sync of favorites and "continue watching" with a Stremio account.
//
//  Entries use the ids of the IPTV addon (iptv:m:ID:ext, iptv:s:ID, iptv:l:ID,
//  iptv:e:ID:ext), the same ones Madar uses, so no metadata lookup is needed.
//  Times in a Stremio library are milliseconds; Lume keeps seconds.
//
//  The sync only reads and writes what the app already stores. It never runs
//  while a player covers the app, because a save on the main context then can
//  stall playback.
//

import Foundation
import Observation
import SwiftData
#if canImport(UIKit)
    import UIKit
#endif

@Observable
final class StremioSync {
    static let shared = StremioSync()

    private(set) var email: String?
    private(set) var isBusy = false
    private(set) var status: String?

    @ObservationIgnored private var container: ModelContainer?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var lastFingerprint = ""
    @ObservationIgnored private var lastSync = Date.distantPast
    @ObservationIgnored private var observingBackground = false

    private init() {}

    var isConnected: Bool {
        email != nil
    }

    // MARK: - Lifecycle

    func start(container: ModelContainer) {
        guard !LumeApp.isTestOrPreviewHost else { return }
        self.container = container
        observeBackground()
        guard let account = StremioAccount.load() else { return }
        email = account.email
        startLoop()
    }

    func signIn(email: String, password: String, container: ModelContainer) async {
        guard !isBusy else { return }
        isBusy = true
        status = nil
        do {
            let address = email.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = try await StremioAPI.login(email: address, password: password)
            let account = StremioAccount(email: address, authKey: key, profileID: ActiveProfileStore.current)
            guard account.save() else {
                throw StremioAPI.Failure(errorDescription: "Couldn't save the sign-in to the keychain.")
            }
            self.email = address
            self.container = container
            isBusy = false
            startLoop()
        } catch {
            status = error.localizedDescription
            isBusy = false
        }
    }

    func signOut() {
        loop?.cancel()
        loop = nil
        StremioAccount.delete()
        StremioSyncState.remove()
        email = nil
        status = nil
        lastFingerprint = ""
    }

    func syncNow() async {
        guard !isBusy, let container, let account = StremioAccount.load() else { return }
        guard !ScreenOccupancy.shared.playerCoversBrowseRoot else { return }
        guard account.profileID == ActiveProfileStore.current else {
            status = "Paused: Stremio belongs to another profile."
            return
        }
        isBusy = true
        defer {
            isBusy = false
            lastSync = Date()
        }
        do {
            try await StremioMerge(account: account, container: container).run()
            status = "Synced with Stremio ✓"
        } catch {
            status = error.localizedDescription
        }
    }

    /// Checks every 20 s for a local change (no network while nothing moved) and
    /// syncs at least every five minutes to pick up changes made elsewhere.
    private func startLoop() {
        loop?.cancel()
        loop = Task { [weak self] in
            // Let launch finish reconciling progress and profiles first.
            try? await Task.sleep(for: .seconds(8))
            while !Task.isCancelled {
                guard let self else { return }
                if let container, !ScreenOccupancy.shared.playerCoversBrowseRoot {
                    let fingerprint = StremioMerge.fingerprint(container.mainContext)
                    if fingerprint != lastFingerprint || Date().timeIntervalSince(lastSync) > 300 {
                        lastFingerprint = fingerprint
                        await syncNow()
                    }
                }
                try? await Task.sleep(for: .seconds(20))
            }
        }
    }

    /// Sends what was just watched when the app is left, before it is suspended.
    private func observeBackground() {
        #if canImport(UIKit)
            guard !observingBackground else { return }
            observingBackground = true
            NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
            ) { _ in
                Task { @MainActor in
                    await BackgroundActivity.perform("Stremio sync") {
                        // The player commits its position on the way out.
                        try? await Task.sleep(for: .seconds(2))
                        await StremioSync.shared.syncNow()
                    }
                }
            }
        #endif
    }
}

/// The ids that were favorites on both sides after the last sync. Without it a
/// title favorited on one side only could mean "added there" or "removed here".
nonisolated struct StremioSyncState: Codable {
    var playlist: String
    var profile: UUID?
    var favorites: [String]

    private static var url: URL? {
        AppDataDirectory.url?.appendingPathComponent("stremio-sync.json", isDirectory: false)
    }

    static func load() -> StremioSyncState? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(StremioSyncState.self, from: data)
    }

    func save() {
        guard let url = Self.url else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(self).write(to: url, options: .atomic)
    }

    static func remove() {
        guard let url else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
