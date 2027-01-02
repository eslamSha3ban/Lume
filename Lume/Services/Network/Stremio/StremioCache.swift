//
//  StremioCache.swift
//  Lume
//
//  A local copy of the account's IPTV entries, so a check downloads only what
//  changed since the last one.
//

import Foundation

struct StremioCache {
    private(set) var entries: [String: [String: Any]] = [:]
    private var email: String

    private static var url: URL? {
        AppDataDirectory.url?.appendingPathComponent("stremio-library.json", isDirectory: false)
    }

    static func load(email: String) -> StremioCache {
        var cache = StremioCache(email: email)
        if let url, let data = try? Data(contentsOf: url),
           let saved = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           saved["email"] as? String == email,
           let entries = saved["entries"] as? [String: [String: Any]]
        {
            cache.entries = entries
        }
        return cache
    }

    static func remove() {
        guard let url else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Asks Stremio what changed and downloads only that. Returns whether
    /// anything differs from the local copy.
    mutating func refresh(authKey: String) async throws -> Bool {
        let index = try await StremioAPI.changeIndex(authKey: authKey).filter { $0.key.hasPrefix("iptv:") }
        let stale = index.compactMap { id, time -> String? in
            guard let known = StremioAPI.date(entries[id]?["_mtime"]) else { return id }
            return abs(known.timeIntervalSince1970 * 1000 - time) > 1 ? id : nil
        }
        let gone = entries.keys.filter { index[$0] == nil }
        for id in gone {
            entries[id] = nil
        }
        // An empty id list must never be sent: there is nothing to fetch.
        if !stale.isEmpty {
            store(try await StremioAPI.library(ids: stale, authKey: authKey))
        }
        return !stale.isEmpty || !gone.isEmpty
    }

    /// Records entries just downloaded or uploaded.
    mutating func store(_ items: [[String: Any]]) {
        for item in items {
            if let id = item["_id"] as? String { entries[id] = item }
        }
    }

    func save() {
        guard let url = Self.url,
              let data = try? JSONSerialization.data(withJSONObject: ["email": email, "entries": entries])
        else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
