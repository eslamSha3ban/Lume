//
//  StremioService.swift
//  Lume
//
//  The app-wide coordinator for the Stremio integration: the stored auth key,
//  the sign-in and sign-out lifecycle, and the two-way library merge between
//  the account's Stremio library and the titles favorited here.
//
//  A shared singleton because the merge runs from the launch task and from the
//  Settings screen alike, and because favorites change from many places that
//  have no access to the SwiftUI environment. It is `@Observable`, so views
//  observe `StremioService.shared` directly.
//
//  Matching is by IMDb id: a Stremio library entry's `_id` is the meta id
//  (`tt…`), which is exactly what `Movie.imdbId` / `Series.imdbId` hold for
//  titles whose provider or enrichment supplied one.
//

import Foundation
import Security
import SwiftData
import SwiftUI

// MARK: - Credentials

/// The account's Stremio auth key plus the email it belongs to, so the
/// Settings row can say who is connected without a network round trip.
nonisolated struct StremioCredential: Codable, Equatable {
    var email: String
    var authKey: String
}

/// Keychain-backed persistence for the Stremio credential. The auth key is a
/// secret — it is a full-access token for the account's Stremio data — so it
/// lives in the keychain rather than `UserDefaults`, encrypted at rest and out
/// of plaintext backups.
///
/// Mirrors `TraktTokenStore`: the SecItem API directly with the safe
/// update-then-add pattern, `AfterFirstUnlock` accessibility so a background
/// merge can read it while the device is locked, and
/// `kSecUseDataProtectionKeychain` to keep macOS aligned with iOS/tvOS.
nonisolated enum StremioCredentialStore {
    private static let service = "bilipp.Lume.stremio"
    private static let account = "auth-key"

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true
        ]
    }

    /// The stored credential, or nil when the user has never signed in (or has
    /// signed out). A keychain miss and an undecodable item are the same thing
    /// to callers: no usable sign-in.
    static func load() -> StremioCredential? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(StremioCredential.self, from: data)
    }

    /// Saves the credential, replacing any existing one. Update-then-add keeps
    /// the item's metadata and avoids a delete/add race.
    @discardableResult
    static func save(_ credential: StremioCredential) -> Bool {
        guard let data = try? JSONEncoder().encode(credential) else { return false }

        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]

        var status = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            status = SecItemAdd(addQuery as CFDictionary, nil)
        }
        return status == errSecSuccess
    }

    /// Removes the stored credential. A missing item is success: the wanted end
    /// state (no credential) already holds.
    @discardableResult
    static func clear() -> Bool {
        let status = SecItemDelete(baseQuery as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

// MARK: - Merge base

/// The ids both libraries held at the end of the last successful merge.
///
/// Without it a merge cannot tell "favorited here" from "removed there" — both
/// look like an id present on one side only — and pushing the wrong reading is
/// exactly how two clients end up undoing each other's removals forever.
nonisolated struct StremioSyncState: Codable, Equatable {
    var libraryIDs: [String] = []
}

/// Stores the merge base in `AppDataDirectory`, never in `UserDefaults`: it
/// grows with the library, and on tvOS an oversized defaults domain ends the
/// app. Losing the file is safe — the next merge then treats both sides as
/// additions, which can add but never delete.
nonisolated enum StremioSyncStateStore {
    private static let directoryName = "Stremio"
    private static let fileName = "stremio.library.json"

    private static var url: URL? {
        AppDataDirectory.url?
            .appendingPathComponent(directoryName, isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
    }

    static func load() -> StremioSyncState {
        guard let url,
              let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder().decode(StremioSyncState.self, from: data)
        else {
            return StremioSyncState()
        }
        return state
    }

    static func save(_ state: StremioSyncState) {
        guard let url else { return }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try JSONEncoder().encode(state).write(to: url, options: .atomic)
        } catch {
            // The base is a merge aid, not user data: a write that fails just
            // costs the next merge its ability to propagate removals.
        }
    }
}

// MARK: - Summary

/// What one merge did, for the Settings screen.
nonisolated struct StremioSyncSummary: Equatable {
    var pushed = 0
    var pulled = 0
    var removedLocally = 0
    var removedRemotely = 0
    var failed = false

    static let failure = StremioSyncSummary(failed: true)

    var changedNothing: Bool {
        pushed == 0 && pulled == 0 && removedLocally == 0 && removedRemotely == 0
    }
}

// MARK: - Service

@MainActor
@Observable
final class StremioService {
    static let shared = StremioService()

    /// The connected account's email, or nil when not connected.
    private(set) var email: String?

    /// Whether a sign-in request is in flight.
    private(set) var isSigningIn = false

    /// A human-readable failure from the last sign-in attempt, surfaced in the
    /// Settings UI. Cleared when a new attempt begins.
    private(set) var connectionError: String?

    /// Whether a library merge is running.
    private(set) var isSyncing = false

    /// The result of the most recent merge, surfaced in the Settings UI.
    private(set) var lastSync: StremioSyncSummary?

    private let client = StremioClient.shared
    private var monitorTask: Task<Void, Never>?
    private var lastFingerprint: String?
    /// TMDB lookups for titles with no IMDb id, kept for the launch.
    private var tmdbCache: [String: StremioTMDBMatch] = [:]

    /// TMDB's image host, at the poster size the app's own artwork uses.
    private static let posterBaseURL = "https://image.tmdb.org/t/p/w500"

    private init() {}

    /// Stremio signs in with the account's own email and password, so there is
    /// no client id or secret to ship: unlike the other Connected Services
    /// entries this one is always offered.
    var isConfigured: Bool {
        true
    }

    var isConnected: Bool {
        email != nil
    }

    // MARK: - Lifecycle

    /// Loads the stored credential at launch and, when there is one, starts the
    /// background merge.
    func start(container: ModelContainer) {
        restore()
        guard isConnected else { return }
        startMonitoring(container: container)
    }

    /// Restores a previously signed-in account. A keychain read, no network.
    func restore() {
        guard let credential = StremioCredentialStore.load() else { return }
        email = credential.email
    }

    /// Keeps the two libraries converged for as long as the app runs: a merge
    /// as soon as the screen is up, then whenever the local favorites change
    /// (checked every 20 s, no network while nothing moved) and at least every
    /// ten minutes to pick up changes made in Stremio.
    private func startMonitoring(container: ModelContainer) {
        guard !LumeApp.isTestOrPreviewHost, monitorTask == nil else { return }

        monitorTask = Task { [weak self] in
            var lastFullSync = Date.distantPast
            await self?.sync(container: container)
            lastFullSync = Date()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                guard let self, !Task.isCancelled else { return }
                let fingerprint = Self.fingerprint(of: container)
                let isDue = Date().timeIntervalSince(lastFullSync) >= 600
                guard fingerprint != self.lastFingerprint || isDue else { continue }
                self.lastFingerprint = fingerprint
                lastFullSync = Date()
                await self.sync(container: container)
            }
        }
    }

    /// Starts the automatic merge for a session that was just connected, so a
    /// first sign-in does not have to wait for the next app launch.
    func beginAutomaticSync(container: ModelContainer) {
        guard isConnected else { return }
        startMonitoring(container: container)
    }

    // MARK: - Connect

    /// Signs in against Stremio's own API and stores the auth key. Returns
    /// whether the account was connected; the failure text lands in
    /// `connectionError`.
    @discardableResult
    func signIn(email: String, password: String) async -> Bool {
        guard !isSigningIn else { return false }

        let address = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty, !password.isEmpty else {
            connectionError = String(localized: "Enter your Stremio email and password.")
            return false
        }

        isSigningIn = true
        connectionError = nil
        defer { isSigningIn = false }

        do {
            let authKey = try await client.login(email: address, password: password)
            guard StremioCredentialStore.save(StremioCredential(email: address, authKey: authKey)) else {
                connectionError = String(localized: "Couldn't save the Stremio sign-in to the keychain.")
                return false
            }
            self.email = address
            return true
        } catch StremioError.api(_, let message) {
            connectionError = message.isEmpty
                ? String(localized: "Stremio rejected that email and password.")
                : message
            return false
        } catch {
            connectionError = String(localized: "Couldn't reach Stremio. Check your connection and try again.")
            return false
        }
    }

    /// Signs out and forgets the merge base, so a different account starts
    /// clean instead of inheriting the previous one's removals.
    func signOut() {
        StremioCredentialStore.clear()
        StremioSyncStateStore.save(StremioSyncState())
        monitorTask?.cancel()
        monitorTask = nil
        lastFingerprint = nil
        email = nil
        lastSync = nil
        connectionError = nil
    }

    // MARK: - Sync

    /// Runs one two-way merge between the Stremio library and the local
    /// favorites. Safe to call at any time: it no-ops when signed out or when a
    /// merge is already running.
    func sync(container: ModelContainer) async {
        guard !isSyncing, let credential = StremioCredentialStore.load() else { return }
        isSyncing = true
        defer { isSyncing = false }

        do {
            let remote = try await client.library(authKey: credential.authKey)
            lastSync = try await merge(remote: remote, authKey: credential.authKey, container: container)
        } catch {
            lastSync = .failure
        }
    }

    /// Three-way merge over the ids in the Stremio library and the ids
    /// favorited here, with `StremioSyncState` as the base:
    ///
    /// - in both: nothing to do.
    /// - here only, in the base: removed in Stremio → unfavorite it here.
    /// - here only, not in the base: added here → push it to Stremio.
    /// - there only, not in the base: added in Stremio → favorite it here.
    /// - there only, in the base: possibly unfavorited here → remove it there,
    ///   but only when the catalog still holds the title and the catalog is not
    ///   empty. A title missing from the favorites may simply not be in this
    ///   catalog (another server, a dropped title, no IMDb id), and deleting it
    ///   from Stremio on that evidence would destroy the user's library.
    ///
    /// Every branch moves the two sides towards the same state and the new
    /// base records the result, so a merge never re-acts on its own work. The
    /// base only ever holds ids the catalog knows, so a Stremio-only title
    /// cannot later read as "removed here".
    private func merge(
        remote: [StremioLibraryItem],
        authKey: String,
        container: ModelContainer
    ) async throws -> StremioSyncSummary {
        let context = ModelContext(container)
        let base = Set(StremioSyncStateStore.load().libraryIDs)

        var remoteByID: [String: StremioLibraryItem] = [:]
        for item in remote where item.type == "movie" || item.type == "series" {
            remoteByID[item.id] = item
        }
        let remotePresent = Set(remoteByID.filter { !$0.value.removed }.keys)
        let local = try await localFavorites(in: context)

        // A store with no titles at all is a wipe or a mid-sync read, never a
        // user removing everything, so nothing may be removed from it.
        let catalogIsEmpty = try isCatalogEmpty(in: context)

        var summary = StremioSyncSummary()
        var toFavorite: [String] = []
        var toUnfavorite: [String] = []
        var toPush: [StremioLibraryItem] = []
        var toRemoveRemotely: [StremioLibraryItem] = []

        let stamp = Self.timestamp()

        for (id, entry) in local where !remotePresent.contains(id) {
            if base.contains(id) {
                toUnfavorite.append(id)
            } else {
                toPush.append(
                    StremioLibraryItem(
                        id: id,
                        name: entry.name,
                        type: entry.kind,
                        mtime: stamp,
                        poster: entry.poster,
                        carrying: remoteByID[id]
                    )
                )
            }
        }

        if !catalogIsEmpty {
            for id in remotePresent where local[id] == nil {
                guard base.contains(id) else {
                    toFavorite.append(id)
                    continue
                }
                // Only a title the catalog knows, and that the user unfavorited
                // here, may be removed in Stremio. Absence from the local
                // favorites is not evidence of a removal: the title may simply
                // not be in this catalog, or may carry no IMDb id at all.
                guard try isInCatalog(imdbID: id, in: context) else { continue }
                guard var item = remoteByID[id] else { continue }
                item.removed = true
                item.temp = false
                item.mtime = stamp
                toRemoveRemotely.append(item)
            }
        }

        // Local side first: a pull that fails here must not leave Stremio
        // believing Lume already agrees with it.
        var pulledIDs: Set<String> = []
        if !toFavorite.isEmpty || !toUnfavorite.isEmpty {
            pulledIDs = favorite(toFavorite, in: context)
            summary.pulled = pulledIDs.count
            summary.removedLocally = unfavorite(toUnfavorite, in: context)
            if context.hasChanges {
                try context.save()
            }
        }

        if !toPush.isEmpty || !toRemoveRemotely.isEmpty {
            try await client.put(toPush + toRemoveRemotely, authKey: authKey)
            summary.pushed = toPush.count
            summary.removedRemotely = toRemoveRemotely.count
        }

        // Only ids the local catalog actually has may enter the base, so a
        // Stremio-only title can never later read as "removed here".
        let localAfter = Set(local.keys)
            .subtracting(toUnfavorite)
            .union(pulledIDs)
        let remoteAfter = remotePresent
            .subtracting(toRemoveRemotely.map(\.id))
            .union(toPush.map(\.id))
        StremioSyncStateStore.save(
            StremioSyncState(libraryIDs: Array(localAfter.intersection(remoteAfter)).sorted())
        )

        return summary
    }

    // MARK: - Local library

    private func localFavorites(in context: ModelContext) async throws -> [String: StremioLocalEntry] {
        var candidates: [StremioLocalCandidate] = []
        let secrets = Self.accountSecrets(in: context)

        let movieDescriptor = FetchDescriptor<Movie>(predicate: #Predicate { $0.isFavorite })
        for movie in try context.fetch(movieDescriptor) {
            candidates.append(
                StremioLocalCandidate(
                    kind: "movie",
                    name: movie.name,
                    imdbID: movie.imdbId?.trimmingCharacters(in: .whitespaces),
                    tmdbID: movie.tmdbId,
                    poster: Self.webURL(movie.streamIcon, secrets: secrets)
                )
            )
        }

        let seriesDescriptor = FetchDescriptor<Series>(predicate: #Predicate { $0.isFavorite })
        for series in try context.fetch(seriesDescriptor) {
            candidates.append(
                StremioLocalCandidate(
                    kind: "series",
                    name: series.name,
                    imdbID: series.imdbId?.trimmingCharacters(in: .whitespaces),
                    tmdbID: series.tmdbId,
                    poster: Self.webURL(series.cover, secrets: secrets)
                )
            )
        }

        var entries: [String: StremioLocalEntry] = [:]
        for candidate in candidates {
            var imdb = candidate.imdbID
            if imdb?.isEmpty == true {
                imdb = nil
            }
            var poster = candidate.poster

            // A title the provider gave no IMDb id for can still be matched by
            // its TMDB id, which is also where its artwork comes from. The same
            // lookup fills in a poster the provider did not give, or one that
            // was dropped for carrying the account password.
            if imdb == nil || poster == nil, let tmdbID = candidate.tmdbID {
                let match = await tmdbMatch(kind: candidate.kind, tmdbID: tmdbID)
                if imdb == nil {
                    imdb = match?.imdbID
                }
                if poster == nil {
                    poster = match?.poster
                }
            }

            guard let imdb, !imdb.isEmpty else { continue }
            entries[imdb] = StremioLocalEntry(kind: candidate.kind, name: candidate.name, poster: poster)
        }

        return entries
    }

    /// Resolves a title's IMDb id and poster from TMDB, once per id per launch.
    private func tmdbMatch(kind: String, tmdbID: Int) async -> StremioTMDBMatch? {
        let client = TMDBClient.shared
        guard client.isConfigured else { return nil }

        let key = "\(kind):\(tmdbID)"
        if let cached = tmdbCache[key] { return cached }

        var imdb: String?
        do {
            let details: TMDBTitleDetails
            if kind == "series" {
                details = try await client.tvDetails(tmdbID)
            } else {
                details = try await client.movieDetails(tmdbID)
            }
            imdb = details.imdbId?.trimmingCharacters(in: .whitespaces)
        } catch {
            imdb = nil
        }

        let match = StremioTMDBMatch(
            imdbID: imdb,
            poster: await tmdbPoster(kind: kind, tmdbID: tmdbID)
        )
        tmdbCache[key] = match
        return match
    }

    /// TMDB's poster for a title, at the size the app's own artwork uses.
    /// `TMDBTitleDetails` carries no poster path, so the image comes from the
    /// same endpoint's plain payload through the client's own `get`.
    private func tmdbPoster(kind: String, tmdbID: Int) async -> String? {
        let path = kind == "series" ? "/tv/\(tmdbID)" : "/movie/\(tmdbID)"
        guard let image: StremioTMDBImage = try? await TMDBClient.shared.get(path),
              let posterPath = image.posterPath, !posterPath.isEmpty
        else {
            return nil
        }
        return Self.posterBaseURL + posterPath
    }

    /// Whether the catalog holds a title with this IMDb id — the only evidence
    /// that a title missing from the favorites was unfavorited rather than
    /// never present.
    private func isInCatalog(imdbID: String, in context: ModelContext) throws -> Bool {
        let wanted = imdbID
        var movieDescriptor = FetchDescriptor<Movie>(predicate: #Predicate { movie in (movie.imdbId ?? "") == wanted })
        movieDescriptor.fetchLimit = 1
        if try !context.fetch(movieDescriptor).isEmpty { return true }

        var seriesDescriptor = FetchDescriptor<Series>(predicate: #Predicate { series in (series.imdbId ?? "") == wanted })
        seriesDescriptor.fetchLimit = 1
        return try !context.fetch(seriesDescriptor).isEmpty
    }

    /// A catalog with nothing in it cannot tell us anything about removals.
    private func isCatalogEmpty(in context: ModelContext) throws -> Bool {
        let movies = try context.fetchCount(FetchDescriptor<Movie>())
        let series = try context.fetchCount(FetchDescriptor<Series>())
        return movies == 0 && series == 0
    }

    /// A poster the provider supplied, if it is a plain web URL that carries no
    /// account credential. A provider's artwork link often embeds the playlist
    /// password, and a poster is uploaded to Stremio's servers, so a URL with
    /// the password in it must never be sent.
    private static func webURL(_ raw: String?, secrets: [String]) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespaces), !trimmed.isEmpty,
              let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            return nil
        }
        let lowered = trimmed.lowercased()
        if secrets.contains(where: { lowered.contains($0.lowercased()) }) {
            return nil
        }
        return trimmed
    }

    /// The playlist passwords that must never leave the device inside a poster
    /// URL, in the plain and percent-encoded forms a provider URL may use.
    /// Usernames are left out: a short one would match almost any URL.
    private static func accountSecrets(in context: ModelContext) -> [String] {
        let playlists = (try? context.fetch(FetchDescriptor<Playlist>())) ?? []
        var secrets: [String] = []
        for playlist in playlists {
            let password = playlist.password.trimmingCharacters(in: .whitespacesAndNewlines)
            guard password.count >= 3 else { continue }
            secrets.append(password)
            if let encoded = password.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
               encoded != password {
                secrets.append(encoded)
            }
        }
        return secrets
    }

    /// Marks the matching catalog titles as favorites, using the same semantic
    /// as the card menus (`isFavorite` plus the watchlist stamp). Returns the
    /// ids it actually found and marked.
    private func favorite(_ ids: [String], in context: ModelContext) -> Set<String> {
        guard !ids.isEmpty else { return [] }
        let wanted = ids
        var matched: Set<String> = []

        let movieDescriptor = FetchDescriptor<Movie>(
            predicate: #Predicate { movie in wanted.contains(movie.imdbId ?? "") }
        )
        for movie in (try? context.fetch(movieDescriptor)) ?? [] where !movie.isFavorite {
            movie.isFavorite = true
            if movie.addedToWatchlistDate == nil {
                movie.addedToWatchlistDate = Date()
            }
            matched.insert(movie.imdbId ?? "")
        }

        let seriesDescriptor = FetchDescriptor<Series>(
            predicate: #Predicate { series in wanted.contains(series.imdbId ?? "") }
        )
        for series in (try? context.fetch(seriesDescriptor)) ?? [] where !series.isFavorite {
            series.isFavorite = true
            if series.addedToWatchlistDate == nil {
                series.addedToWatchlistDate = Date()
            }
            matched.insert(series.imdbId ?? "")
        }

        return matched
    }

    /// Clears the favorite state of the matching catalog titles with the app's
    /// one unfavorite semantic, so the iCloud mirror record is removed too.
    private func unfavorite(_ ids: [String], in context: ModelContext) -> Int {
        guard !ids.isEmpty else { return 0 }
        let unwanted = ids
        var changed = 0

        let movieDescriptor = FetchDescriptor<Movie>(
            predicate: #Predicate { movie in unwanted.contains(movie.imdbId ?? "") }
        )
        for movie in (try? context.fetch(movieDescriptor)) ?? [] where movie.isFavorite {
            MediaFavorites.clearFavoriteState(movie)
            changed += 1
        }

        let seriesDescriptor = FetchDescriptor<Series>(
            predicate: #Predicate { series in unwanted.contains(series.imdbId ?? "") }
        )
        for series in (try? context.fetch(seriesDescriptor)) ?? [] where series.isFavorite {
            MediaFavorites.clearFavoriteState(series)
            changed += 1
        }

        return changed
    }

    /// A cheap signature of the local favorites, compared every 20 s so a merge
    /// only runs when something moved.
    private static func fingerprint(of container: ModelContainer) -> String {
        let context = ModelContext(container)
        var ids: [String] = []

        let movieDescriptor = FetchDescriptor<Movie>(predicate: #Predicate { $0.isFavorite })
        if let movies = try? context.fetch(movieDescriptor) {
            ids.append(contentsOf: movies.compactMap(\.imdbId))
        }

        let seriesDescriptor = FetchDescriptor<Series>(predicate: #Predicate { $0.isFavorite })
        if let series = try? context.fetch(seriesDescriptor) {
            ids.append(contentsOf: series.compactMap(\.imdbId))
        }

        return ids.sorted().joined(separator: ",")
    }

    /// Stremio stamps `_mtime` as an RFC 3339 instant, which is also what its
    /// own client writes.
    private static func timestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
}

/// What the local side needs to know about a favorite it is about to push.
nonisolated struct StremioLocalEntry {
    var kind: String
    var name: String
    var poster: String?
}

/// A favorite as read from the catalog, before its IMDb id is resolved.
nonisolated struct StremioLocalCandidate {
    var kind: String
    var name: String
    var imdbID: String?
    var tmdbID: Int?
    var poster: String?
}

/// What TMDB knows about a title that matters here.
nonisolated struct StremioTMDBMatch {
    var imdbID: String?
    var poster: String?
}

/// The one field of TMDB's plain title payload this integration needs.
nonisolated struct StremioTMDBImage: Decodable {
    var posterPath: String?

    enum CodingKeys: String, CodingKey {
        case posterPath = "poster_path"
    }
}
