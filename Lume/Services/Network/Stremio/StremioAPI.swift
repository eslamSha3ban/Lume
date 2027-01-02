//
//  StremioAPI.swift
//  Lume
//
//  The few Stremio account calls the sync needs, and the keychain item that
//  holds the signed-in account. The password is sent once and never stored.
//

import Foundation
import Security

nonisolated struct StremioAccount: Codable {
    var email: String
    var authKey: String
    /// The Lume profile that signed in. Other profiles have their own favorites
    /// and history, so the sync stays paused while one of them is active.
    var profileID: UUID?

    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "bilipp.Lume.stremio",
            kSecAttrAccount as String: "account",
            kSecUseDataProtectionKeychain as String: true
        ]
    }

    static func load() -> StremioAccount? {
        var search = query
        search[kSecReturnData as String] = true
        search[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(search as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data
        else { return nil }
        return try? JSONDecoder().decode(StremioAccount.self, from: data)
    }

    func save() -> Bool {
        guard let data = try? JSONEncoder().encode(self) else { return false }
        SecItemDelete(Self.query as CFDictionary)
        var item = Self.query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func delete() {
        SecItemDelete(query as CFDictionary)
    }
}

enum StremioAPI {
    nonisolated struct Failure: LocalizedError {
        let errorDescription: String?
    }

    private static func call(_ method: String, _ body: [String: Any]) async throws -> Any {
        guard let url = URL(string: "https://api.strem.io/api/" + method) else {
            throw Failure(errorDescription: "Stremio")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, _) = try await URLSession.shared.data(for: request)
        let json = (try JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if let error = json["error"] as? [String: Any] {
            throw Failure(errorDescription: error["message"] as? String ?? "Stremio error")
        }
        guard let result = json["result"] else { throw Failure(errorDescription: "Stremio error") }
        return result
    }

    static func login(email: String, password: String) async throws -> String {
        let result = try await call("login", ["type": "Login", "email": email, "password": password, "facebook": false])
        guard let key = (result as? [String: Any])?["authKey"] as? String else {
            throw Failure(errorDescription: "Stremio error")
        }
        return key
    }

    /// The id and modification time (milliseconds) of every library entry:
    /// what changed, without downloading the entries. Takes no other options.
    static func changeIndex(authKey: String) async throws -> [String: Double] {
        let body: [String: Any] = ["authKey": authKey, "collection": "libraryItem"]
        guard let rows = try await call("datastoreMeta", body) as? [[Any]] else {
            throw Failure(errorDescription: "Stremio error")
        }
        var index: [String: Double] = [:]
        for row in rows where row.count >= 2 {
            if let id = row[0] as? String, let time = row[1] as? NSNumber { index[id] = time.doubleValue }
        }
        return index
    }

    /// The listed entries only.
    static func library(ids: [String], authKey: String) async throws -> [[String: Any]] {
        let body: [String: Any] = ["authKey": authKey, "collection": "libraryItem", "ids": ids, "all": false]
        guard let items = try await call("datastoreGet", body) as? [[String: Any]] else {
            throw Failure(errorDescription: "Stremio error")
        }
        return items
    }

    static func put(_ changes: [[String: Any]], authKey: String) async throws {
        _ = try await call("datastorePut", ["authKey": authKey, "collection": "libraryItem", "changes": changes])
    }

    static func string(_ date: Date) -> String {
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return format.string(from: date)
    }

    static func date(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = format.date(from: text) { return date }
        format.formatOptions = [.withInternetDateTime]
        return format.date(from: text)
    }
}
