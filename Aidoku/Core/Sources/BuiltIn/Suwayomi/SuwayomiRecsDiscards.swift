//
//  SuwayomiRecsDiscards.swift
//  Aidoku
//
//  SUWA-45: «No me interesa». One global meta per discarded manga on the Suwayomi server
//  (`suwa.recs.no.v1.<mangaId>`): the app writes and deletes them, the suwa-recs service only reads them.
//  `SuwayomiRecsReader` stays read only (D24); everything that writes is here, and nothing else.
//

import AidokuRunner
import Combine
import Foundation

/// A discarded manga as the server keeps it.
struct SuwayomiDiscard: Codable, Equatable, Sendable, Identifiable {
    let mangaId: Int
    let at: String?
    let title: String?
    /// The server source id (`s`).
    let sourceId: String?
    /// The manga's url on the source, as the SERVER has it (never the web address).
    let url: String?

    var id: Int { mangaId }
}

/// Key and value of a discard (D1).
enum SuwayomiDiscardCodec {
    static let prefix = "suwa.recs.no.v1."
    static let maxTitle = 200
    static let maxUrl = 1000

    static func key(_ mangaId: Int) -> String {
        "\(prefix)\(mangaId)"
    }

    static func mangaId(ofKey key: String) -> Int? {
        guard key.hasPrefix(prefix), let id = Int(key.dropFirst(prefix.count)), id > 0 else { return nil }
        return id
    }

    private struct Value: Encodable {
        let v = 1
        let at: String
        let t: String
        let s: String
        let u: String
    }

    /// `{"v":1,"at":…,"t":…,"s":…,"u":…}` with the title cut at 200 and the url at 1000 characters.
    static func encode(title: String, sourceId: String, url: String, at: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let value = Value(at: at, t: String(title.prefix(maxTitle)), s: sourceId, u: String(url.prefix(maxUrl)))
        return (try? encoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    private struct Raw: Decodable {
        let v: Int?
        let at: String?
        let t: String?
        let s: String?
        let u: String?

        enum CodingKeys: String, CodingKey { case v, at, t, s, u }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            v = try? container.decodeIfPresent(Int.self, forKey: .v)
            at = try? container.decodeIfPresent(String.self, forKey: .at)
            t = try? container.decodeIfPresent(String.self, forKey: .t)
            s = (try? container.decodeIfPresent(String.self, forKey: .s))
                ?? (try? container.decodeIfPresent(Int64.self, forKey: .s)).map { String($0) }
            u = try? container.decodeIfPresent(String.self, forKey: .u)
        }
    }

    /// A discard from its meta. The id of the key always counts; a broken value (or one that isn't `v` 1)
    /// leaves the other fields empty (R4).
    static func decode(key: String, value: String?) -> SuwayomiDiscard? {
        guard let mangaId = mangaId(ofKey: key) else { return nil }
        guard
            let data = value?.data(using: .utf8),
            let raw = try? JSONDecoder().decode(Raw.self, from: data),
            raw.v == 1
        else {
            return .init(mangaId: mangaId, at: nil, title: nil, sourceId: nil, url: nil)
        }
        return .init(mangaId: mangaId, at: raw.at, title: raw.t, sourceId: raw.s?.isEmpty == false ? raw.s : nil, url: raw.u)
    }
}

/// Writes and reads the discards of one connection: the two mutations of D24 (set and delete a global meta
/// whose key starts with `suwa.recs.no.v1.`) and the queries around them.
struct SuwayomiRecsDiscards: Sendable {
    let parentKey: String
    let helper: SuwayomiHelper
    let deadline: TimeInterval

    init(parentKey: String, transport: SuwayomiHelper.Transport? = nil, deadline: TimeInterval = SuwayomiRecs.timeout) {
        self.parentKey = parentKey
        self.helper = SuwayomiHelper(sourceKey: parentKey, transport: transport)
        self.deadline = deadline
    }

    // MARK: Payloads

    private struct InfoPayload: Encodable {
        let operationName = "SuwaDiscardInfo"
        let variables: Variables
        let query = """
            query SuwaDiscardInfo($id: Int!) {
              manga(id: $id) { title url sourceId }
            }
            """

        struct Variables: Encodable { let id: Int }
    }

    private struct SetPayload: Encodable {
        let operationName = "SuwaDiscardSet"
        let variables: Variables
        let query = """
            mutation SuwaDiscardSet($key: String!, $value: String!) {
              setGlobalMeta(input: {meta: {key: $key, value: $value}}) {
                meta { key value }
              }
            }
            """

        struct Variables: Encodable {
            let key: String
            let value: String
        }
    }

    private struct DeletePayload: Encodable {
        let operationName = "SuwaDiscardDelete"
        let variables: Variables
        let query = """
            mutation SuwaDiscardDelete($key: String!) {
              deleteGlobalMeta(input: {key: $key}) {
                meta { key value }
              }
            }
            """

        struct Variables: Encodable { let key: String }
    }

    private struct ListPayload: Encodable {
        let operationName = "SuwaDiscardList"
        let variables = Variables(prefix: SuwayomiDiscardCodec.prefix)
        let query = """
            query SuwaDiscardList($prefix: String!) {
              descartes: metas(filter: {key: {startsWith: $prefix}}) {
                nodes { key value }
              }
            }
            """

        struct Variables: Encodable { let prefix: String }
    }

    private struct CheckPayload: Encodable {
        let operationName = "SuwaDiscardCheck"
        let variables: Variables
        let query = """
            query SuwaDiscardCheck($key: String!) {
              descartes: metas(condition: {key: $key}) {
                nodes { key }
              }
            }
            """

        struct Variables: Encodable { let key: String }
    }

    private struct LibraryPayload: Encodable {
        let operationName = "SuwaDiscardLibrary"
        let variables: Variables
        let query = """
            query SuwaDiscardLibrary($ids: [Int!]!) {
              mangas(filter: {id: {in: $ids}, inLibrary: {equalTo: true}}) {
                nodes { id }
              }
            }
            """

        struct Variables: Encodable { let ids: [Int] }
    }

    // MARK: Answers (R9, R10: what must exist is not optional)

    private struct InfoResponse: Decodable {
        let data: DataContainer

        struct DataContainer: Decodable {
            let manga: Manga
        }

        struct Manga: Decodable {
            let title: String
            let url: String
            let sourceId: String

            enum CodingKeys: String, CodingKey { case title, url, sourceId }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                title = try container.decode(String.self, forKey: .title)
                url = try container.decode(String.self, forKey: .url)
                if let text = try? container.decode(String.self, forKey: .sourceId) {
                    sourceId = text
                } else {
                    sourceId = String(try container.decode(Int64.self, forKey: .sourceId))
                }
            }
        }
    }

    private struct SetResponse: Decodable {
        let data: DataContainer

        struct DataContainer: Decodable {
            let setGlobalMeta: Payload
        }

        struct Payload: Decodable {
            let meta: Meta
        }

        struct Meta: Decodable {
            let key: String
        }
    }

    private struct DeleteResponse: Decodable {
        let data: DataContainer

        struct DataContainer: Decodable {
            let deleteGlobalMeta: Payload
        }

        /// The payload must exist; `meta` is null when the key wasn't there (nothing to delete is a success).
        struct Payload: Decodable {
            let meta: SetResponse.Meta?
        }
    }

    private struct ListResponse: Decodable {
        let data: DataContainer?

        struct DataContainer: Decodable {
            let descartes: SuwayomiRecs.MetaConnection?
        }
    }

    private struct LibraryResponse: Decodable {
        let data: DataContainer?

        struct DataContainer: Decodable {
            let mangas: Connection?
        }

        struct Connection: Decodable {
            let nodes: [Node]?
        }

        struct Node: Decodable {
            let id: Int
        }
    }

    // MARK: Calls

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = .current
        return formatter.string(from: date)
    }

    /// Discards a manga: its title, source and url are asked to the server right before writing (R13) and
    /// the write only counts if the server answers with the same key (R9).
    func save(mangaId: Int, now: Date = Date()) async throws -> SuwayomiDiscard {
        try await SuwayomiRecs.withDeadline(deadline) { [self] in
            // both requests go to the same server: if it changed between them nothing is written (B4)
            let server = try helper.getConfiguredServer()
            let info: InfoResponse = try await helper.request(
                body: InfoPayload(variables: .init(id: mangaId)),
                timeout: deadline
            )
            guard (try? helper.getConfiguredServer()) == server else { throw SourceError.networkError }
            let key = SuwayomiDiscardCodec.key(mangaId)
            let at = Self.timestamp(now)
            let manga = info.data.manga
            let value = SuwayomiDiscardCodec.encode(title: manga.title, sourceId: manga.sourceId, url: manga.url, at: at)
            let response: SetResponse = try await helper.request(
                body: SetPayload(variables: .init(key: key, value: value)),
                timeout: deadline
            )
            guard response.data.setGlobalMeta.meta.key == key else { throw SourceError.networkError }
            return SuwayomiDiscardCodec.decode(key: key, value: value)
                ?? .init(mangaId: mangaId, at: at, title: manga.title, sourceId: manga.sourceId, url: manga.url)
        }
    }

    /// Takes a manga's discard away. A key that wasn't there is not an error.
    func delete(mangaId: Int) async throws {
        try await SuwayomiRecs.withDeadline(deadline) { [self] in
            let _: DeleteResponse = try await helper.request(
                body: DeletePayload(variables: .init(key: SuwayomiDiscardCodec.key(mangaId))),
                timeout: deadline
            )
        }
    }

    /// Every discard on the server. `nodes: []` is «none»; a missing answer or one with errors is a failure (R10).
    func read() async throws -> [SuwayomiDiscard] {
        try await SuwayomiRecs.withDeadline(deadline) { [self] in
            let response: ListResponse = try await helper.request(body: ListPayload(), timeout: deadline)
            guard let nodes = response.data?.descartes?.nodes else { throw SourceError.networkError }
            return nodes.compactMap { node in
                node.key.flatMap { SuwayomiDiscardCodec.decode(key: $0, value: node.value) }
            }
        }
    }

    /// Whether the key of the manga exists on the server (after a write whose answer was lost, R12).
    func isStored(mangaId: Int) async throws -> Bool {
        try await SuwayomiRecs.withDeadline(deadline) { [self] in
            let response: ListResponse = try await helper.request(
                body: CheckPayload(variables: .init(key: SuwayomiDiscardCodec.key(mangaId))),
                timeout: deadline
            )
            guard let nodes = response.data?.descartes?.nodes else { throw SourceError.networkError }
            return !nodes.isEmpty
        }
    }

    /// Which of the ids are in the library of the server (R14).
    func inLibrary(ids: [Int]) async throws -> Set<Int> {
        guard !ids.isEmpty else { return [] }
        return try await SuwayomiRecs.withDeadline(deadline) { [self] in
            let response: LibraryResponse = try await helper.request(
                body: LibraryPayload(variables: .init(ids: ids)),
                timeout: deadline
            )
            guard let nodes = response.data?.mangas?.nodes else { throw SourceError.networkError }
            return Set(nodes.map(\.id))
        }
    }
}

/// The only owner of the discards of one connection (R11): «Para ti», «Relacionados», the manga page and
/// «Descartados» all look at this object. It keeps what the server has plus what is being written, and a
/// copy in Caches/.
@MainActor
final class SuwayomiDiscardStore: ObservableObject {
    private enum Intent {
        case discard(SuwayomiDiscard)
        case restore
    }

    /// What is shown as discarded: the server's plus the local pending ones, minus the ones being restored.
    @Published private(set) var discards: [Int: SuwayomiDiscard] = [:]
    /// Sent after `discards` has changed (a `@Published` sink would see the old value).
    let didChange = PassthroughSubject<Void, Never>()

    private let api: SuwayomiRecsDiscards
    private let cacheFile: URL?
    private let now: () -> Date
    private let appLibrary: AppLibrary
    private var confirmed: [Int: SuwayomiDiscard] = [:]
    private var pending: [Int: Intent] = [:]
    private var normalizedTitles: Set<String> = []
    private var generation: [Int: Int] = [:]
    private var counter = 0
    private var chains: [Int: Task<Bool, Never>] = [:]
    private var writeEpoch = 0
    /// B4: raised by `reset()`. A write or a read that began under an older one touches nothing when it ends.
    private var epoch = 0
    /// The `writeEpoch` at the last reset: a read begun before it (a smaller token) is from another server.
    private var epochStart = 0
    private var lastWrite: [Int: Int] = [:]
    private var lastRead: Date?
    private static let libraryBatch = 200

    private(set) static var stores: [String: SuwayomiDiscardStore] = [:]

    /// The store of a connection: one for the whole app.
    static func shared(for parentKey: String) -> SuwayomiDiscardStore {
        if let store = stores[parentKey] { return store }
        let store = SuwayomiDiscardStore(
            parentKey: parentKey,
            cacheDirectory: defaultCacheDirectory
        )
        stores[parentKey] = store
        return store
    }

    /// Tests: this store is the one of `parentKey`.
    static func register(_ store: SuwayomiDiscardStore, for parentKey: String) {
        stores[parentKey] = store
    }

    /// The address or the user of a connection changed (A7): what was hidden belongs to another server.
    nonisolated static func connectionChanged(_ parentKey: String) {
        try? FileManager.default.removeItem(at: copyFile(parentKey: parentKey, directory: defaultCacheDirectory))
        Task { @MainActor in
            stores[parentKey]?.reset()
            NotificationCenter.default.post(name: .suwayomiConnectionChanged, object: parentKey)
        }
    }

    private nonisolated static var defaultCacheDirectory: URL {
        FileManager.default.cachesDirectory.appendingPathComponent("SuwayomiRecs", isDirectory: true)
    }

    private nonisolated static func copyFile(parentKey: String, directory: URL) -> URL {
        directory.appendingPathComponent("discards-\(parentKey.directoryName).json")
    }

    /// Forgets everything: the store and its copy (the discards were of another server).
    func reset() {
        epoch += 1
        writeEpoch += 1
        epochStart = writeEpoch
        confirmed = [:]
        pending = [:]
        generation = [:]
        lastWrite = [:]
        lastRead = nil
        if let cacheFile { try? FileManager.default.removeItem(at: cacheFile) }
        publish()
    }

    /// The manga of `ids` that are in the app's library; nil while it can't be read (A2).
    typealias AppLibrary = @Sendable ([MangaIdentifier]) async -> Set<MangaIdentifier>?

    /// `cacheDirectory` nil: memory only (tests).
    init(
        parentKey: String,
        transport: SuwayomiHelper.Transport? = nil,
        cacheDirectory: URL? = nil,
        deadline: TimeInterval = SuwayomiRecs.timeout,
        now: @escaping () -> Date = Date.init,
        appLibrary: @escaping AppLibrary = { await DataRepositories.shared.library.contained(in: $0) }
    ) {
        self.api = SuwayomiRecsDiscards(parentKey: parentKey, transport: transport, deadline: deadline)
        self.cacheFile = cacheDirectory.map { Self.copyFile(parentKey: parentKey, directory: $0) }
        self.now = now
        self.appLibrary = appLibrary
        if
            let cacheFile, let data = try? Data(contentsOf: cacheFile),
            let stored = try? JSONDecoder().decode([SuwayomiDiscard].self, from: data)
        {
            confirmed = Dictionary(stored.map { ($0.mangaId, $0) }, uniquingKeysWith: { first, _ in first })
        }
        publish()
    }

    var count: Int { discards.count }

    /// The discards, the latest first (for «Descartados»).
    var sorted: [SuwayomiDiscard] {
        discards.values.sorted { ($0.at ?? "", $0.mangaId) > ($1.at ?? "", $1.mangaId) }
    }

    /// Whether a recommendation is hidden: its id, if the discard is of the same source (or the discard has
    /// no source: a broken value), or the same normalized title whatever the id (R4, D6).
    func isDiscarded(mangaId: Int, title: String, serverSourceId: String) -> Bool {
        if let discard = discards[mangaId], discard.sourceId == nil || discard.sourceId == serverSourceId {
            return true
        }
        let normalized = GlobalSearch.normalizedTitle(title)
        return !normalized.isEmpty && normalizedTitles.contains(normalized)
    }

    // MARK: Reading

    /// Call before a read starts: what is written after this point is not undone by that read (R12).
    func beginRead() -> Int {
        writeEpoch
    }

    /// The discards a read found. Whatever has a write pending, or finished one after the read began, keeps
    /// its local state. Then the ones of manga already in the library are deleted (R14).
    func apply(serverDiscards: [SuwayomiDiscard], readToken: Int) async {
        // a read begun before a change of server belongs to the old one: nothing, not even `lastRead` (B4)
        guard readToken >= epochStart else { return }
        lastRead = now()
        let server = Dictionary(serverDiscards.map { ($0.mangaId, $0) }, uniquingKeysWith: { first, _ in first })
        var merged = confirmed
        for id in Set(confirmed.keys).union(server.keys) {
            if pending[id] != nil || (lastWrite[id] ?? 0) > readToken { continue }
            merged[id] = server[id]
        }
        confirmed = merged
        saveCopy()
        publish()

        await dropLibraryOnes(readToken: readToken)
    }

    /// R14 corrected (A2): a discard goes when the manga is in the library of the server AND in the app's, and the
    /// discard wasn't written after this read began. In batches of 200, with no cap. Until the app's library
    /// can be read nothing is dropped.
    private func dropLibraryOnes(readToken: Int) async {
        let myEpoch = epoch
        let candidates = confirmed.keys.filter { pending[$0] == nil && (lastWrite[$0] ?? 0) <= readToken }.sorted()
        var deletions: [Task<Bool, Never>] = []
        for start in stride(from: 0, to: candidates.count, by: Self.libraryBatch) {
            let batch = Array(candidates[start..<min(start + Self.libraryBatch, candidates.count)])
            let found = try? await api.inLibrary(ids: batch).intersection(batch)
            guard epoch == myEpoch else { return }
            guard let onServer = found, !onServer.isEmpty else { continue }
            let identifiers = onServer.sorted().compactMap { id in
                confirmed[id]?.sourceId.map {
                    (id, MangaIdentifier(sourceKey: SuwayomiServerSourceConfig.key(parentKey: api.parentKey, serverSourceId: $0), mangaKey: "\(id)"))
                }
            }
            let known = await appLibrary(identifiers.map(\.1))
            guard epoch == myEpoch else { return }
            guard let inApp = known else { break }
            // the answers took time: whatever was written meanwhile stays
            for (id, identifier) in identifiers where inApp.contains(identifier) {
                guard pending[id] == nil, (lastWrite[id] ?? 0) <= readToken, confirmed[id] != nil else { continue }
                confirmed[id] = nil
                deletions.append(enqueue(id, .restore))
            }
        }
        saveCopy()
        publish()
        for deletion in deletions {
            _ = await deletion.value
        }
    }

    /// Reads the discards from the server and applies them, at most once every 60 s (for the pages that don't
    /// read «Para ti»: the manga page).
    func refresh() async {
        if let lastRead, now().timeIntervalSince(lastRead) <= SuwayomiRecs.refreshInterval { return }
        let token = beginRead()
        guard let discards = try? await api.read() else { return }
        await apply(serverDiscards: discards, readToken: token)
    }

    // MARK: Writing (R12: in series per manga, the last intention wins)

    /// Discards a manga. It disappears at once; false if it couldn't be saved (then it is back).
    @discardableResult
    func discard(mangaId: Int, title: String, serverSourceId: String) async -> Bool {
        let local = SuwayomiDiscard(
            mangaId: mangaId, at: nil, title: title, sourceId: serverSourceId, url: nil
        )
        return await enqueue(mangaId, .discard(local)).value
    }

    /// «Deshacer» / «Permitir que vuelva a salir». False if it couldn't be undone.
    @discardableResult
    func restore(mangaId: Int) async -> Bool {
        await enqueue(mangaId, .restore).value
    }

    /// D8: the manga went into the library.
    func libraryAdded(mangaId: Int) {
        guard discards[mangaId] != nil else { return }
        _ = enqueue(mangaId, .restore)
    }

    private func enqueue(_ mangaId: Int, _ intent: Intent) -> Task<Bool, Never> {
        counter += 1
        let ticket = counter
        generation[mangaId] = ticket
        pending[mangaId] = intent
        publish()
        let previous = chains[mangaId]
        let task = Task { [self] in
            _ = await previous?.value
            return await perform(mangaId, intent, ticket)
        }
        chains[mangaId] = task
        return task
    }

    private func perform(_ mangaId: Int, _ intent: Intent, _ ticket: Int) async -> Bool {
        // a newer intention for this manga is queued behind: it decides
        guard generation[mangaId] == ticket else { return true }
        // a change of server while this runs (B4): it ends without touching state, copy or `lastRead`
        let myEpoch = epoch
        var succeeded = true
        do {
            switch intent {
                case .discard:
                    let saved = try await api.save(mangaId: mangaId, now: now())
                    guard epoch == myEpoch else { return true }
                    confirmed[mangaId] = saved
                case .restore:
                    try await api.delete(mangaId: mangaId)
                    guard epoch == myEpoch else { return true }
                    confirmed[mangaId] = nil
            }
        } catch {
            // the answer may have been lost and the write not: read the key again before deciding
            let check = try? await api.isStored(mangaId: mangaId)
            guard epoch == myEpoch else { return true }
            if let stored = check {
                switch intent {
                    case let .discard(local):
                        if stored { confirmed[mangaId] = confirmed[mangaId] ?? local } else { succeeded = false }
                    case .restore:
                        if stored { succeeded = false } else { confirmed[mangaId] = nil }
                }
            } else {
                succeeded = false
            }
            if !succeeded {
                LogManager.logger.warn("Descarte de \(mangaId) sin guardar: \(error)")
            }
        }
        writeEpoch += 1
        lastWrite[mangaId] = writeEpoch
        if generation[mangaId] == ticket {
            pending[mangaId] = nil
        }
        saveCopy()
        publish()
        return succeeded
    }

    // MARK: State

    private func publish() {
        var visible = confirmed
        for (id, intent) in pending {
            switch intent {
                case let .discard(local): visible[id] = visible[id] ?? local
                case .restore: visible[id] = nil
            }
        }
        normalizedTitles = Set(visible.values.compactMap { $0.title.map(GlobalSearch.normalizedTitle) }.filter { !$0.isEmpty })
        if visible != discards {
            discards = visible
            didChange.send()
        }
    }

    private func saveCopy() {
        guard let cacheFile else { return }
        cacheFile.deletingLastPathComponent().createDirectory()
        if let data = try? JSONEncoder().encode(confirmed.values.sorted { $0.mangaId < $1.mangaId }) {
            try? data.write(to: cacheFile, options: .atomic)
        }
    }
}

extension Notification.Name {
    /// The server or user of a Suwayomi connection changed, or the connection went: `object` is its key (B4).
    static let suwayomiConnectionChanged = Notification.Name("suwayomiConnectionChanged")
}
