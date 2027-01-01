//
//  StremioClient.swift
//  Lume
//
//  Stateless networking client for Stremio's own API (api.strem.io): the
//  email/password login that mints an auth key, and the datastore endpoints
//  that hold the account's library.
//
//  The wire format is stremio-core's rather than a REST convention: every call
//  is a POST to `/api/<endpoint>` whose JSON body carries its own `type` tag
//  (login) or the `authKey` + `collection` pair (datastore), and every answer
//  arrives with a 200 status as either `{"result": …}` or
//  `{"error": {"message": …, "code": …}}`.
//

import Foundation

// MARK: - Errors

enum StremioError: Error, Equatable {
    case invalidResponse
    case server(Int)
    case decoding
    /// Stremio's own envelope: `{"error": {"message": …, "code": …}}`.
    case api(code: Int, message: String)
}

// MARK: - Library items

/// One entry of the account's Stremio library, in the shape stremio-core keeps
/// in its `libraryItem` collection.
///
/// A removal is not a delete: the item is written back with `removed` set, so
/// the id stays reserved in the datastore and a re-add is the same id again.
nonisolated struct StremioLibraryItem: Codable, Equatable {
    var id: String
    var name: String
    var type: String
    var poster: String?
    var posterShape: String
    var removed: Bool
    var temp: Bool
    var ctime: String?
    var mtime: String
    var state: StremioLibraryState

    enum CodingKeys: String, CodingKey {
        case id = "_id"
        case name
        case type
        case poster
        case posterShape
        case removed
        case temp
        case ctime = "_ctime"
        case mtime = "_mtime"
        case state
    }

    /// A library entry written from Lume, stamped with `mtime` as its
    /// modification time.
    ///
    /// `carrying` is the account's existing document for the same id, when
    /// there is one: a write replaces the whole document, so its playback state
    /// and creation time have to be carried forward or a re-add would wipe the
    /// user's progress.
    init(
        id: String,
        name: String,
        type: String,
        mtime: String,
        poster: String? = nil,
        carrying existing: StremioLibraryItem? = nil
    ) {
        self.id = id
        self.name = name
        self.type = type
        self.poster = poster ?? existing?.poster
        posterShape = existing?.posterShape ?? "poster"
        removed = false
        temp = false
        ctime = existing?.ctime ?? mtime
        self.mtime = mtime
        state = existing?.state ?? StremioLibraryState()
    }

    /// Tolerant of the fields Stremio leaves out: `posterShape` and
    /// `behaviorHints` are optional on the server side, and an older item may
    /// carry none of the newer state keys.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        type = try container.decodeIfPresent(String.self, forKey: .type) ?? "other"
        poster = try container.decodeIfPresent(String.self, forKey: .poster)
        posterShape = try container.decodeIfPresent(String.self, forKey: .posterShape) ?? "poster"
        removed = try container.decodeIfPresent(Bool.self, forKey: .removed) ?? false
        temp = try container.decodeIfPresent(Bool.self, forKey: .temp) ?? false
        ctime = try container.decodeIfPresent(String.self, forKey: .ctime)
        mtime = try container.decodeIfPresent(String.self, forKey: .mtime) ?? ""
        state = (try? container.decode(StremioLibraryState.self, forKey: .state)) ?? StremioLibraryState()
    }
}

/// The playback state stremio-core keeps beside a library entry. Lume only
/// writes it back unchanged (or zeroed for a new entry), but every field
/// without a server-side default has to be present on a write.
nonisolated struct StremioLibraryState: Codable, Equatable {
    var lastWatched: String?
    var timeWatched: Int
    var timeOffset: Int
    var overallTimeWatched: Int
    var timesWatched: Int
    var flaggedWatched: Int
    var duration: Int
    var videoID: String?
    var watched: String?
    var lastVidReleased: String?
    var noNotif: Bool

    enum CodingKeys: String, CodingKey {
        case lastWatched
        case timeWatched
        case timeOffset
        case overallTimeWatched
        case timesWatched
        case flaggedWatched
        case duration
        case watched
        case lastVidReleased
        case noNotif
        case videoID = "video_id"
    }

    init() {
        lastWatched = nil
        timeWatched = 0
        timeOffset = 0
        overallTimeWatched = 0
        timesWatched = 0
        flaggedWatched = 0
        duration = 0
        videoID = nil
        watched = nil
        lastVidReleased = nil
        noNotif = false
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        lastWatched = try container.decodeIfPresent(String.self, forKey: .lastWatched)
        timeWatched = try container.decodeIfPresent(Int.self, forKey: .timeWatched) ?? 0
        timeOffset = try container.decodeIfPresent(Int.self, forKey: .timeOffset) ?? 0
        overallTimeWatched = try container.decodeIfPresent(Int.self, forKey: .overallTimeWatched) ?? 0
        timesWatched = try container.decodeIfPresent(Int.self, forKey: .timesWatched) ?? 0
        flaggedWatched = try container.decodeIfPresent(Int.self, forKey: .flaggedWatched) ?? 0
        duration = try container.decodeIfPresent(Int.self, forKey: .duration) ?? 0
        videoID = try container.decodeIfPresent(String.self, forKey: .videoID)
        watched = try container.decodeIfPresent(String.self, forKey: .watched)
        lastVidReleased = try container.decodeIfPresent(String.self, forKey: .lastVidReleased)
        noNotif = try container.decodeIfPresent(Bool.self, forKey: .noNotif) ?? false
    }
}

// MARK: - Client

/// Read/write Stremio client. Stateless: the caller supplies the auth key for
/// everything but the login itself, so the key's lifecycle lives in
/// `StremioService`.
nonisolated struct StremioClient {
    static let shared = StremioClient()

    /// The datastore collection stremio-core keeps the library in.
    static let libraryCollection = "libraryItem"

    private let baseURL = "https://api.strem.io/api"
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    // MARK: - Auth

    /// Exchanges an email/password pair for the account's auth key. A rejected
    /// pair comes back as Stremio's error envelope, not a 401.
    func login(email: String, password: String) async throws -> String {
        let body = LoginRequest(email: email, password: password)
        let response: AuthResponse = try await post("login", body: body)
        return response.authKey
    }

    // MARK: - Library

    /// Every entry in the account's library, removals included — the caller
    /// filters on `removed`.
    func library(authKey: String) async throws -> [StremioLibraryItem] {
        let body = DatastoreGetRequest(authKey: authKey, collection: Self.libraryCollection)
        return try await post("datastoreGet", body: body)
    }

    /// Writes entries back in one call: additions as full items, removals as
    /// the same item with `removed` set.
    func put(_ changes: [StremioLibraryItem], authKey: String) async throws {
        guard !changes.isEmpty else { return }
        let body = DatastorePutRequest(authKey: authKey, collection: Self.libraryCollection, changes: changes)
        let _: SuccessResponse = try await post("datastorePut", body: body)
    }

    // MARK: - Transport

    private func post<Body: Encodable, Result: Decodable>(_ endpoint: String, body: Body) async throws -> Result {
        guard let url = URL(string: baseURL + "/" + endpoint) else { throw StremioError.invalidResponse }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Lume", forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw StremioError.invalidResponse }
        guard (200 ... 299).contains(http.statusCode) else { throw StremioError.server(http.statusCode) }

        let envelope: Envelope<Result>
        do {
            envelope = try JSONDecoder().decode(Envelope<Result>.self, from: data)
        } catch {
            throw StremioError.decoding
        }
        if let error = envelope.error {
            throw StremioError.api(code: error.code, message: error.message)
        }
        guard let result = envelope.result else { throw StremioError.decoding }
        return result
    }
}

// MARK: - Wire types

private nonisolated struct Envelope<Result: Decodable>: Decodable {
    let result: Result?
    let error: APIError?
}

private nonisolated struct APIError: Decodable {
    let message: String
    let code: Int
}

/// `{"type":"Login","email":…,"password":…,"facebook":false}` — stremio-core's
/// auth request, tagged the way its serde enum writes it.
private nonisolated struct LoginRequest: Encodable {
    let type = "Login"
    let email: String
    let password: String
    let facebook = false
}

private nonisolated struct AuthResponse: Decodable {
    let authKey: String
}

/// `{"authKey":…,"collection":…,"ids":[],"all":true}` — the whole library, in
/// the exact shape stremio-core asks for it.
private nonisolated struct DatastoreGetRequest: Encodable {
    let authKey: String
    let collection: String
    let ids: [String] = []
    let all = true
}

/// `{"authKey":…,"collection":…,"changes":[…]}`
private nonisolated struct DatastorePutRequest: Encodable {
    let authKey: String
    let collection: String
    let changes: [StremioLibraryItem]
}

private nonisolated struct SuccessResponse: Decodable {
    let success: Bool
}
