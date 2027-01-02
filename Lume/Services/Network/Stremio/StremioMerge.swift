//
//  StremioMerge.swift
//  Lume
//
//  One merge pass between the Stremio library and the first Xtream playlist.
//

import Foundation
import SwiftData

struct StremioMerge {
    private let account: StremioAccount
    private let container: ModelContainer
    private let context: ModelContext

    init(account: StremioAccount, container: ModelContainer) {
        self.account = account
        self.container = container
        context = container.mainContext
    }

    /// A Stremio id split into its parts.
    private struct Key {
        let kind: String
        let number: Int

        init?(_ id: String) {
            let parts = id.split(separator: ":").map(String.init)
            guard parts.count >= 3, parts[0] == "iptv", ["m", "s", "l"].contains(parts[1]),
                  let number = Int(parts[2])
            else { return nil }
            kind = parts[1]
            self.number = number
        }
    }

    /// The newest local position of one movie or series.
    private struct Watched {
        var videoID: String
        var position: Double
        var duration: Int?
        var finished: Bool
        var date: Date
    }

    /// Shows whose episodes were already asked for in this launch, so an empty
    /// answer from the provider isn't requested again on every pass.
    private static var requestedSeries: Set<String> = []

    /// Returns false when a player opened and nothing was merged.
    func run(cache: inout StremioCache) async throws -> Bool {
        let playlists = try context.fetch(FetchDescriptor<Playlist>(sortBy: [SortDescriptor(\.addedAt)]))
        guard let playlist = playlists.first(where: { $0.sourceType == .xtream }) else {
            throw StremioAPI.Failure(errorDescription: "Stremio sync needs an Xtream playlist.")
        }
        let prefix = playlist.id.uuidString

        var remote: [String: [String: Any]] = [:]
        for (id, entry) in cache.entries where Key(id) != nil {
            remote[id] = entry
        }
        await loadMissingEpisodes(remote, playlist: playlist)
        // The network calls above take a while; a player may have opened since.
        guard !ScreenOccupancy.shared.playerCoversBrowseRoot else { return false }

        var base: Set<String> = []
        // The newest Stremio watch time already taken in, per title. Without it
        // a title removed from Recently Watched here is pulled right back.
        var seen: [String: Double] = [:]
        if let state = StremioSyncState.load(), state.playlist == prefix, state.profile == account.profileID {
            base = Set(state.favorites)
            seen = state.watched ?? [:]
        }

        for (id, entry) in remote {
            guard let key = Key(id) else { continue }
            pullFavorite(id, key: key, entry: entry, prefix: prefix, base: base)
            if let date = pullProgress(key: key, entry: entry, prefix: prefix, seen: seen[id]) {
                seen[id] = date
            }
        }
        if context.hasChanges { try context.save() }
        // Kept even if the upload below fails.
        StremioSyncState(playlist: prefix, profile: account.profileID, favorites: base.sorted(), watched: seen).save()

        var changes: [String: [String: Any]] = [:]
        let favorites = try localFavorites(prefix: prefix, playlist: playlist)
        pushFavorites(favorites, remote: remote, base: base, prefix: prefix, changes: &changes)
        let pushed = try pushProgress(prefix: prefix, playlist: playlist, remote: remote, changes: &changes)

        if !changes.isEmpty {
            try await StremioAPI.put(Array(changes.values), authKey: account.authKey)
            cache.store(Array(changes.values))
        }

        let synced = favorites.keys.filter { id in
            let entry = changes[id] ?? remote[id]
            return entry.map { inLibrary($0) } ?? false
        }
        seen.merge(pushed) { max($0, $1) }
        StremioSyncState(playlist: prefix, profile: account.profileID, favorites: synced.sorted(), watched: seen).save()
        return true
    }

    /// A cheap summary of what the sync reads locally.
    static func fingerprint(_ context: ModelContext) -> String {
        let movies = (try? context.fetch(FetchDescriptor<Movie>(predicate: #Predicate { $0.isFavorite }))) ?? []
        let series = (try? context.fetch(FetchDescriptor<Series>(predicate: #Predicate { $0.isFavorite }))) ?? []
        let live = (try? context.fetch(FetchDescriptor<LiveStream>(predicate: #Predicate { $0.isFavorite }))) ?? []
        var movie = FetchDescriptor<Movie>(
            predicate: #Predicate { $0.lastWatchedDate != nil },
            sortBy: [SortDescriptor(\.lastWatchedDate, order: .reverse)]
        )
        movie.fetchLimit = 1
        var show = FetchDescriptor<Series>(
            predicate: #Predicate { $0.lastWatchedDate != nil },
            sortBy: [SortDescriptor(\.lastWatchedDate, order: .reverse)]
        )
        show.fetchLimit = 1
        let ids = (movies.map(\.id) + series.map(\.id) + live.map(\.id)).sorted().joined()
        let watchedMovie = (try? context.fetch(movie))?.first?.lastWatchedDate?.timeIntervalSince1970 ?? 0
        let watchedShow = (try? context.fetch(show))?.first?.lastWatchedDate?.timeIntervalSince1970 ?? 0
        return "\(ids)|\(watchedMovie)|\(watchedShow)"
    }

    // MARK: - Catalog rows

    private func movieRow(_ id: String) -> Movie? {
        var descriptor = FetchDescriptor<Movie>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first
    }

    private func seriesRow(_ id: String) -> Series? {
        var descriptor = FetchDescriptor<Series>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first
    }

    private func liveRow(_ id: String) -> LiveStream? {
        var descriptor = FetchDescriptor<LiveStream>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first
    }

    private func favoritable(_ key: Key, prefix: String) -> (any FavoriteOrderable)? {
        switch key.kind {
        case "m": movieRow("\(prefix)-movie-\(key.number)")
        case "s": seriesRow("\(prefix)-series-\(key.number)")
        default: liveRow("\(prefix)-live-\(key.number)")
        }
    }

    // MARK: - Stremio to Lume

    private func flag(_ entry: [String: Any], _ name: String) -> Bool {
        entry[name] as? Bool ?? false
    }

    private func inLibrary(_ entry: [String: Any]) -> Bool {
        !flag(entry, "removed") && !flag(entry, "temp")
    }

    private func pullFavorite(_ id: String, key: Key, entry: [String: Any], prefix: String, base: Set<String>) {
        guard let row = favoritable(key, prefix: prefix) else { return }
        if inLibrary(entry), !row.isFavorite, !base.contains(id) {
            row.isFavorite = true
            (row as? any WatchlistFavoritable)?.addedToWatchlistDate = Date()
        } else if flag(entry, "removed"), !flag(entry, "temp"), row.isFavorite, base.contains(id) {
            // Only an explicit removal counts; a missing entry deletes nothing.
            MediaFavorites.clearFavoriteState(row)
        }
    }

    /// Returns the entry's watch time once its local row was found, so it isn't
    /// applied again. Nil leaves it to be retried.
    private func pullProgress(key: Key, entry: [String: Any], prefix: String, seen: Double?) -> Double? {
        guard key.kind != "l", let state = entry["state"] as? [String: Any],
              let date = StremioAPI.date(state["lastWatched"])
        else { return nil }
        let watchedAt = date.timeIntervalSince1970
        if let seen, watchedAt - seen <= 2 { return nil }
        let offset = (state["timeOffset"] as? NSNumber)?.doubleValue ?? 0
        let duration = (state["duration"] as? NSNumber)?.doubleValue ?? 0
        guard duration > 0 else { return nil }
        let position = offset / 1000
        let total = duration / 1000
        let finished = offset == 0 || offset / duration >= 0.9

        if key.kind == "m" {
            guard let movie = movieRow("\(prefix)-movie-\(key.number)") else { return nil }
            guard date.timeIntervalSince(movie.lastWatchedDate ?? .distantPast) > 2,
                  offset > 0 || movie.watchProgress > 0
            else { return watchedAt }
            movie.watchProgress = offset == 0 ? total : position
            movie.isWatched = finished
            movie.lastWatchedDate = date
            if movie.durationSecs == nil { movie.durationSecs = Int(total) }
        } else {
            let video = (state["video_id"] as? String ?? "").split(separator: ":").map(String.init)
            guard video.count >= 3, video[1] == "e",
                  let series = seriesRow("\(prefix)-series-\(key.number)"),
                  let episode = series.episodes.first(where: { $0.episodeId == video[2] })
            else { return nil }
            guard date.timeIntervalSince(episode.lastWatchedDate ?? .distantPast) > 2,
                  offset > 0 || episode.watchProgress > 0
            else { return watchedAt }
            episode.watchProgress = offset == 0 ? total : position
            episode.isWatched = finished
            episode.lastWatchedDate = date
            if episode.durationSecs == nil { episode.durationSecs = Int(total) }
            if date > (series.lastWatchedDate ?? .distantPast) { series.lastWatchedDate = date }
        }
        return watchedAt
    }

    /// Lume fetches a show's episodes only when its page is opened. Fetch them
    /// for the few shows Stremio has newer progress on.
    private func loadMissingEpisodes(_ remote: [String: [String: Any]], playlist: Playlist) async {
        let prefix = playlist.id.uuidString
        let recent = remote.compactMap { id, entry -> (Int, Date)? in
            guard let key = Key(id), key.kind == "s", let state = entry["state"] as? [String: Any],
                  let date = StremioAPI.date(state["lastWatched"])
            else { return nil }
            return (key.number, date)
        }
        .sorted { $0.1 > $1.1 }

        var fetched = 0
        for (number, _) in recent where fetched < 5 {
            guard let series = seriesRow("\(prefix)-series-\(number)"), series.episodes.isEmpty,
                  Self.requestedSeries.insert(series.id).inserted
            else { continue }
            fetched += 1
            let manager = ContentSyncManager(modelContainer: container)
            guard let episodes = try? await manager.fetchEpisodes(
                seriesId: series.seriesId, seriesElementId: series.id, playlist: playlist
            ), series.episodes.isEmpty else { continue }
            series.insertEpisodes(episodes, into: context)
        }
    }

    // MARK: - Lume to Stremio

    /// A title favorited here, with what a new Stremio entry needs.
    private struct Favorite {
        let name: String
        let type: String
        let poster: String?
    }

    private func localFavorites(prefix: String, playlist: Playlist) throws -> [String: Favorite] {
        var result: [String: Favorite] = [:]
        for movie in try context.fetch(FetchDescriptor<Movie>(predicate: #Predicate { $0.isFavorite }))
            where movie.id.hasPrefix(prefix)
        {
            result[movieID(movie)] = Favorite(name: movie.name, type: "movie", poster: poster(movie.streamIcon, playlist))
        }
        for series in try context.fetch(FetchDescriptor<Series>(predicate: #Predicate { $0.isFavorite }))
            where series.id.hasPrefix(prefix)
        {
            result["iptv:s:\(series.seriesId)"] = Favorite(
                name: series.name, type: "series", poster: poster(series.cover, playlist)
            )
        }
        for stream in try context.fetch(FetchDescriptor<LiveStream>(predicate: #Predicate { $0.isFavorite }))
            where stream.id.hasPrefix(prefix)
        {
            result["iptv:l:\(stream.streamId)"] = Favorite(name: stream.name, type: "tv", poster: poster(stream.streamIcon, playlist))
        }
        return result
    }

    private func movieID(_ movie: Movie) -> String {
        "iptv:m:\(movie.streamId):\(movie.containerExtension ?? "mp4")"
    }

    /// A poster link can carry the playlist password; never upload one that does.
    private func poster(_ raw: String?, _ playlist: Playlist) -> String? {
        guard let raw, raw.lowercased().hasPrefix("http") else { return nil }
        if !playlist.password.isEmpty, raw.contains(playlist.password) { return nil }
        return raw
    }

    private func pushFavorites(
        _ favorites: [String: Favorite],
        remote: [String: [String: Any]],
        base: Set<String>,
        prefix: String,
        changes: inout [String: [String: Any]]
    ) {
        let now = StremioAPI.string(Date())
        for (id, favorite) in favorites {
            if let entry = remote[id], inLibrary(entry) { continue }
            var entry = remote[id] ?? newEntry(id, name: favorite.name, type: favorite.type, poster: favorite.poster)
            entry["removed"] = false
            entry["temp"] = false
            entry["_mtime"] = now
            changes[id] = entry
        }
        // Every favorite gone at once looks like a wiped store, not a choice.
        if favorites.isEmpty, base.count > 3 { return }
        for id in base where favorites[id] == nil {
            guard var entry = remote[id], inLibrary(entry), let key = Key(id),
                  let row = favoritable(key, prefix: prefix), !row.isFavorite
            else { continue }
            entry["removed"] = true
            entry["_mtime"] = now
            changes[id] = entry
        }
    }

    private func pushProgress(
        prefix: String,
        playlist: Playlist,
        remote: [String: [String: Any]],
        changes: inout [String: [String: Any]]
    ) throws -> [String: Double] {
        var pushed: [String: Double] = [:]
        var latest: [String: (Watched, String, String, String?)] = [:]

        var movies = FetchDescriptor<Movie>(
            predicate: #Predicate { $0.lastWatchedDate != nil },
            sortBy: [SortDescriptor(\.lastWatchedDate, order: .reverse)]
        )
        movies.fetchLimit = 100
        for movie in try context.fetch(movies) where movie.id.hasPrefix(prefix) && movie.watchProgress > 0 {
            let id = movieID(movie)
            let watched = Watched(
                videoID: id, position: movie.watchProgress, duration: movie.durationSecs,
                finished: movie.isWatched, date: movie.lastWatchedDate ?? .distantPast
            )
            latest[id] = (watched, movie.name, "movie", poster(movie.streamIcon, playlist))
        }

        var episodes = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.lastWatchedDate != nil },
            sortBy: [SortDescriptor(\.lastWatchedDate, order: .reverse)]
        )
        episodes.fetchLimit = 200
        for episode in try context.fetch(episodes) where episode.watchProgress > 0 {
            guard let series = episode.series, series.id.hasPrefix(prefix) else { continue }
            let id = "iptv:s:\(series.seriesId)"
            // Newest first, so the first episode of a show wins.
            guard latest[id] == nil else { continue }
            let watched = Watched(
                videoID: "iptv:e:\(episode.episodeId):\(episode.containerExtension)",
                position: episode.watchProgress, duration: episode.durationSecs,
                finished: episode.isWatched, date: episode.lastWatchedDate ?? .distantPast
            )
            latest[id] = (watched, series.name, "series", poster(series.cover, playlist))
        }

        for (id, (watched, name, type, image)) in latest {
            var entry = changes[id] ?? remote[id] ?? newEntry(id, name: name, type: type, poster: image)
            var state = entry["state"] as? [String: Any] ?? emptyState
            let theirs = StremioAPI.date(state["lastWatched"]) ?? .distantPast
            guard watched.date.timeIntervalSince(theirs) > 2 else { continue }

            // Lume doesn't always know a movie's length. Keep Stremio's, or
            // assume one long enough that the title stays resumable.
            let known = watched.duration.map(Double.init)
                ?? (state["duration"] as? NSNumber).map { $0.doubleValue / 1000 }
            let duration = max(known ?? 0, known == nil ? max(5400, watched.position + 600) : watched.position)

            state["timeOffset"] = watched.finished ? 0 : Int(watched.position * 1000)
            state["duration"] = Int(duration * 1000)
            state["video_id"] = watched.videoID
            state["lastWatched"] = StremioAPI.string(watched.date)
            entry["state"] = state
            entry["_mtime"] = StremioAPI.string(Date())
            // A watch-only entry has to be "temp" to show in Continue Watching.
            if flag(entry, "removed") { entry["temp"] = true }
            changes[id] = entry
            pushed[id] = watched.date.timeIntervalSince1970
        }
        return pushed
    }

    private var emptyState: [String: Any] {
        [
            "lastWatched": "", "timeWatched": 0, "timeOffset": 0, "overallTimeWatched": 0, "timesWatched": 0,
            "flaggedWatched": 0, "duration": 0, "video_id": "", "watched": "", "noNotif": false
        ]
    }

    /// A Stremio entry that is not in the library yet.
    private func newEntry(_ id: String, name: String, type: String, poster: String?) -> [String: Any] {
        let now = StremioAPI.string(Date())
        return [
            "_id": id, "name": name, "type": type, "poster": poster ?? "",
            "posterShape": type == "tv" ? "square" : "poster", "removed": true, "temp": true,
            "_ctime": now, "_mtime": now, "state": emptyState, "behaviorHints": [String: Any]()
        ]
    }
}
