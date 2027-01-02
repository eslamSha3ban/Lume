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
    @ObservationIgnored private var lastCheck = Date.distantPast
    /// Set until a merge completes, so a change fetched while a player was
    /// opening is still applied later.
    @ObservationIgnored private var needsMerge = true
    @ObservationIgnored private var observingAppState = false

    private init() {}

    var isConnected: Bool {
        email != nil
    }

    // MARK: - Lifecycle

    func start(container: ModelContainer) {
        guard !LumeApp.isTestOrPreviewHost else { return }
        self.container = container
        observeAppState()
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
        StremioCache.remove()
        needsMerge = true
        email = nil
        status = nil
        lastFingerprint = ""
    }

    /// Checks Stremio for changes and merges when either side changed, or
    /// always when `force` is set.
    func syncNow(force: Bool = true) async {
        guard !isBusy, let container, let account = StremioAccount.load() else { return }
        guard !ScreenOccupancy.shared.playerCoversBrowseRoot else { return }
        guard account.profileID == ActiveProfileStore.current else {
            status = "Paused: Stremio belongs to another profile."
            return
        }
        isBusy = true
        defer {
            isBusy = false
            lastCheck = Date()
        }
        do {
            var cache = StremioCache.load(email: account.email)
            if try await cache.refresh(authKey: account.authKey) {
                needsMerge = true
                cache.save()
            }
            let fingerprint = StremioMerge.fingerprint(container.mainContext)
            if force || needsMerge || fingerprint != lastFingerprint {
                if try await StremioMerge(account: account, container: container).run(cache: &cache) {
                    cache.save()
                    needsMerge = false
                    lastFingerprint = fingerprint
                }
            }
            status = "Synced with Stremio ✓"
        } catch {
            status = error.localizedDescription
        }
    }

    /// Every 10 s looks for a local change (no network); every 30 s asks
    /// Stremio what changed there.
    private func startLoop() {
        loop?.cancel()
        loop = Task { [weak self] in
            // Let launch finish reconciling progress and profiles first.
            try? await Task.sleep(for: .seconds(4))
            while !Task.isCancelled {
                guard let self else { return }
                if let container, !ScreenOccupancy.shared.playerCoversBrowseRoot {
                    let isDue = Date().timeIntervalSince(lastCheck) >= 30
                    if isDue || StremioMerge.fingerprint(container.mainContext) != lastFingerprint {
                        await syncNow(force: false)
                    }
                }
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    /// Syncs as soon as the app is opened or returned to, and sends what was
    /// just watched when it is left, before it is suspended.
    private func observeAppState() {
        #if canImport(UIKit)
            guard !observingAppState else { return }
            observingAppState = true
            NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { _ in
                Task { @MainActor in
                    // At launch the loop's delayed first pass covers this.
                    guard StremioSync.shared.lastCheck != .distantPast else { return }
                    await StremioSync.shared.syncNow()
                }
            }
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
    /// Newest watch time (seconds since 1970) taken in or sent, per title.
    var watched: [String: Double]?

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
