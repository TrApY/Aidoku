//
//  SuwayomiRecs.swift
//  Aidoku
//
//  SUWA-18: «Para ti» (Explorar) and «Relacionados» (manga page), read from the metas the suwa-recs
//  service writes on the Suwayomi server. The app only READS them (never writes to the server) and only
//  reads again on pull to refresh: nothing is computed here. Nothing goes to Core Data or UserDefaults: a
//  memory cache per session and a copy in Caches/.
//

import AidokuRunner
import Foundation

enum SuwayomiRecs {
    /// Global meta: «Para ti» (up to 20).
    static let forYouKey = "suwa.recs.v1"
    /// Manga meta (library manga only): «Relacionados» (up to 10).
    static let relatedKey = "suwa.related.v1"
    /// Global meta: state of the last run.
    static let statusKey = "suwa.recs.estado.v1"
    /// Global meta: up to 30 more, same format and the same `at` as the list (SUWA-45 D3, R2).
    static let reserveKey = "suwa.recs.reserva.v1"
    /// How many «Para ti» shows.
    static let visibleLimit = 20
    /// R7: how long what is shown stays fresh when the tab or the app comes back.
    static let refreshInterval: TimeInterval = 60
    /// Longest wait for a whole read (meta + titles and covers).
    static let timeout: TimeInterval = 10

    /// One recommendation of the meta: `m` manga id, `s` server source id, `p` score, `r` reason.
    struct Item: Equatable, Sendable {
        let mangaId: Int
        let serverSourceId: String
        let score: Double?
        let reason: String
    }

    /// A decoded meta value (D3). Anything not valid is `empty`.
    struct List: Equatable, Sendable {
        let at: String?
        let items: [Item]

        static let empty = List(at: nil, items: [])
    }

    /// `suwa.recs.estado.v1`.
    struct Status: Equatable, Sendable, Codable {
        let at: String?
        let ok: Bool
        let message: String?
    }

    /// What is shown for a recommendation (titles and covers come from the server, not from the meta).
    struct Entry: Codable, Equatable, Sendable, Identifiable {
        let mangaId: Int
        /// The child source `<connection>.<server source id>`.
        let sourceKey: String
        let title: String
        let cover: String?
        let reason: String
        let sourceName: String

        var id: Int { mangaId }

        /// The server source id (the last part of the child key `<connection>.<id>`).
        var serverSourceId: String {
            String(sourceKey.split(separator: ".").last ?? "")
        }

        var manga: AidokuRunner.Manga {
            .init(sourceKey: sourceKey, key: "\(mangaId)", title: title, cover: cover)
        }
    }

    /// «Para ti»: the list, its date (`at` of `suwa.recs.v1`) and the state of the last run.
    struct ForYouResult: Codable, Equatable, Sendable {
        let at: String?
        let entries: [Entry]
        let status: Status?
        /// SUWA-45 D3: what follows the list, only if the service published it with the same `at` (R2).
        var reserve: [Entry] = []
        /// The service published a reserve (even an empty one) for this list.
        var reservePublished = false
    }

    /// What one read of «Para ti» brings: the result and the discards on the server (nil: they couldn't be read).
    struct ForYouRead: Sendable {
        let result: ForYouResult
        let discards: [SuwayomiDiscard]?
    }

    /// What «Para ti» shows (D3): list and reserve together without repeats and without what is hidden, the
    /// first 20. The filter is applied here, when drawing, never when the lists are stored (R11).
    static func visible(
        _ result: ForYouResult,
        isHidden: (Entry) -> Bool,
        limit: Int = visibleLimit
    ) -> [Entry] {
        var seen = Set<Int>()
        var shown: [Entry] = []
        for entry in result.entries + result.reserve where seen.insert(entry.mangaId).inserted && !isHidden(entry) {
            shown.append(entry)
            if shown.count == limit { break }
        }
        return shown
    }

    // MARK: Decoding (D3)

    private struct RawList: Decodable {
        let v: Int?
        let at: String?
        let items: [RawItem]?

        enum CodingKeys: String, CodingKey { case v, at, items }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            v = try? container.decodeIfPresent(Int.self, forKey: .v)
            at = try? container.decodeIfPresent(String.self, forKey: .at)
            items = try? container.decodeIfPresent([RawItem].self, forKey: .items)
        }
    }

    /// Every field is optional and of the right type or nil: one bad element never drops the others.
    private struct RawItem: Decodable {
        let m: Int?
        let s: String?
        let p: Double?
        let r: String?

        enum CodingKeys: String, CodingKey { case m, s, p, r }

        init(from decoder: Decoder) throws {
            let container = try? decoder.container(keyedBy: CodingKeys.self)
            m = try? container?.decodeIfPresent(Int.self, forKey: .m)
            s = (try? container?.decodeIfPresent(String.self, forKey: .s))
                ?? (try? container?.decodeIfPresent(Int64.self, forKey: .s)).map { String($0) }
            p = try? container?.decodeIfPresent(Double.self, forKey: .p)
            r = try? container?.decodeIfPresent(String.self, forKey: .r)
        }
    }

    private struct RawStatus: Decodable {
        let v: Int?
        let at: String?
        let ok: Bool?
        let msg: String?
    }

    /// A meta value: `v` other than 1, broken JSON or no `items` = empty; extra fields are ignored and
    /// incomplete elements (no manga id or no source id) skipped; a repeated manga keeps its first place.
    static func decode(_ value: String?) -> List {
        guard
            let data = value?.data(using: .utf8),
            let raw = try? JSONDecoder().decode(RawList.self, from: data),
            raw.v == 1,
            let rawItems = raw.items
        else {
            return .empty
        }
        var seen = Set<Int>()
        var items: [Item] = []
        for item in rawItems {
            guard
                let mangaId = item.m, mangaId > 0,
                let sourceId = item.s, !sourceId.isEmpty, sourceId.allSatisfy(\.isNumber),
                seen.insert(mangaId).inserted
            else { continue }
            items.append(.init(mangaId: mangaId, serverSourceId: sourceId, score: item.p, reason: item.r ?? ""))
        }
        return .init(at: raw.at, items: items)
    }

    /// `suwa.recs.estado.v1` (nil if missing or not valid).
    static func decodeStatus(_ value: String?) -> Status? {
        guard
            let data = value?.data(using: .utf8),
            let raw = try? JSONDecoder().decode(RawStatus.self, from: data),
            raw.v == 1,
            let ok = raw.ok
        else {
            return nil
        }
        return .init(at: raw.at, ok: ok, message: raw.msg)
    }

    /// The child source of a server source id, as the app keys it (`SuwayomiServerSourceConfig.key`).
    static func childKey(parentKey: String, serverSourceId: String) -> String {
        SuwayomiServerSourceConfig.key(parentKey: parentKey, serverSourceId: serverSourceId)
    }

    /// The entries in the meta's order: ids the server doesn't have anymore are skipped, and so are manga
    /// already in the library (and `excluding`, the manga whose page is shown).
    static func entries(
        items: [Item],
        nodes: [MangaNode],
        parentKey: String,
        baseUrl: URL,
        excluding: Int? = nil,
        sourceName: (String) -> String? = { SuwayomiConnections.shared.child($0)?.name }
    ) -> [Entry] {
        let byId = Dictionary(nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return items.compactMap { item -> Entry? in
            guard
                item.mangaId != excluding,
                let node = byId[item.mangaId],
                node.inLibrary != true,
                let title = node.title, !title.isEmpty
            else { return nil }
            let key = childKey(parentKey: parentKey, serverSourceId: item.serverSourceId)
            return Entry(
                mangaId: item.mangaId,
                sourceKey: key,
                title: title,
                cover: node.thumbnailUrl.flatMap { URL(string: $0, relativeTo: baseUrl)?.absoluteString },
                reason: item.reason,
                sourceName: sourceName(key) ?? node.source?.displayName ?? ""
            )
        }
    }

    // MARK: Manga page (A2)

    /// The manga whose «Relacionados» can be read: a library manga of a server source (nil otherwise, and
    /// then nothing is asked to the server and nothing is drawn).
    static func relatedTarget(
        sourceKey: String,
        mangaKey: String,
        inLibrary: Bool,
        child: (String) -> SuwayomiServerSourceConfig? = { SuwayomiConnections.shared.child($0) }
    ) -> (parentKey: String, mangaId: Int)? {
        guard inLibrary, let config = child(sourceKey), let mangaId = Int(mangaKey) else { return nil }
        return (config.parentKey, mangaId)
    }

    /// The section is drawn only with entries (no gap and no loading text otherwise).
    static func showsRelated(_ entries: [Entry]) -> Bool {
        !entries.isEmpty
    }

    /// «Relacionados» of a manga page: memory cache of the session unless `force` (pull to refresh); a
    /// failed read falls back to the copy in Caches/, and to nothing.
    static func loadRelated(
        sourceKey: String,
        mangaKey: String,
        inLibrary: Bool,
        force: Bool = false,
        cache: SuwayomiRecsCache = .shared,
        transport: SuwayomiHelper.Transport? = nil,
        child: (String) -> SuwayomiServerSourceConfig? = { SuwayomiConnections.shared.child($0) }
    ) async -> [Entry] {
        guard let target = relatedTarget(sourceKey: sourceKey, mangaKey: mangaKey, inLibrary: inLibrary, child: child) else {
            return []
        }
        let key = "\(target.parentKey)|related|\(target.mangaId)"
        if !force, let cached: [Entry] = await cache.memory(key) {
            return cached
        }
        let reader = SuwayomiRecsReader(parentKey: target.parentKey, transport: transport)
        do {
            let entries = try await reader.related(mangaId: target.mangaId)
            await cache.set(entries, for: key)
            return entries
        } catch {
            LogManager.logger.warn("Relacionados de \(target.mangaId) no leídos: \(error)")
            return await cache.stored(key) ?? []
        }
    }

    // MARK: SUWA-45 · «Relacionados» and the manga page

    /// The service keeps 15 «Relacionados» and the page shows 10 (D23, R11).
    static let relatedLimit = 10

    /// «Relacionados» when drawing: without what is discarded, the first 10.
    static func relatedVisible(_ entries: [Entry], isHidden: (Entry) -> Bool, limit: Int = relatedLimit) -> [Entry] {
        var seen = Set<Int>()
        return Array(entries.filter { seen.insert($0.mangaId).inserted && !isHidden($0) }.prefix(limit))
    }

    /// «Relacionados» stays drawn while there is a notice, even if its last card was discarded (so «Deshacer» stays).
    static func showsRelatedSection(visible: [Entry], notice: ForYouNotice?) -> Bool {
        !visible.isEmpty || notice != nil
    }

    /// Where a discard of a manga page goes: only a manga of a server source that isn't in the library (D18).
    static func discardTarget(
        sourceKey: String,
        mangaKey: String,
        inLibrary: Bool,
        child: (String) -> SuwayomiServerSourceConfig? = { SuwayomiConnections.shared.child($0) }
    ) -> (parentKey: String, serverSourceId: String, mangaId: Int)? {
        guard !inLibrary, let config = child(sourceKey), let mangaId = Int(mangaKey) else { return nil }
        return (config.parentKey, config.serverSourceId, mangaId)
    }

    /// D8: a manga that goes into the library loses its discard.
    @MainActor
    static func libraryAdded(
        sourceKey: String,
        mangaKey: String,
        child: (String) -> SuwayomiServerSourceConfig? = { SuwayomiConnections.shared.child($0) },
        storeFor: (String) -> SuwayomiDiscardStore = { SuwayomiDiscardStore.shared(for: $0) }
    ) {
        guard let config = child(sourceKey), let mangaId = Int(mangaKey) else { return }
        storeFor(config.parentKey).libraryAdded(mangaId: mangaId)
    }

    // MARK: Explorar › Para ti (A3)

    /// «Actualizado: <fecha>» from the `at` of `suwa.recs.v1` (nil if it can't be read).
    static func updatedText(
        at: String?,
        format: String = NSLocalizedString("FOR_YOU_UPDATED"),
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String? {
        guard let at else { return nil }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime]
        guard let date = parser.date(from: at) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return String(format: format, formatter.string(from: date))
    }

    // MARK: Server answers

    struct MangaNode: Decodable, Sendable {
        let id: Int
        let title: String?
        let thumbnailUrl: String?
        let inLibrary: Bool?
        let sourceId: String?
        let source: Source?

        struct Source: Decodable, Sendable {
            let displayName: String?
        }
    }

    struct MetaNode: Decodable, Sendable {
        let key: String?
        let value: String?
    }

    struct MetaConnection: Decodable, Sendable {
        let nodes: [MetaNode]?
    }

    /// Every field optional: an answer with GraphQL `errors` (a key or manga that doesn't exist) decodes
    /// as «no data» instead of failing.
    struct ForYouResponse: Decodable, Sendable {
        let data: DataContainer?

        struct DataContainer: Decodable, Sendable {
            let recs: MetaConnection?
            let reserva: MetaConnection?
            let estado: MetaConnection?
            let descartes: MetaConnection?
        }
    }

    struct RelatedResponse: Decodable, Sendable {
        let data: DataContainer?

        struct DataContainer: Decodable, Sendable {
            let manga: Manga?
        }

        struct Manga: Decodable, Sendable {
            let meta: [MetaNode]?
        }
    }

    struct MangasResponse: Decodable, Sendable {
        let data: DataContainer?

        struct DataContainer: Decodable, Sendable {
            let mangas: Connection?
        }

        struct Connection: Decodable, Sendable {
            let nodes: [MangaNode]?
        }
    }

    /// Runs `operation` for at most `seconds` (URLRequest timeouts are idle timeouts, not deadlines).
    static func withDeadline<T: Sendable>(
        _ seconds: TimeInterval,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let value = first else {
                throw SourceError.networkError
            }
            return value
        }
    }
}

/// Reads the metas of one Suwayomi connection (read only: queries, never mutations).
struct SuwayomiRecsReader: Sendable {
    let parentKey: String
    let helper: SuwayomiHelper
    let deadline: TimeInterval

    init(parentKey: String, transport: SuwayomiHelper.Transport? = nil, deadline: TimeInterval = SuwayomiRecs.timeout) {
        self.parentKey = parentKey
        self.helper = SuwayomiHelper(sourceKey: parentKey, transport: transport)
        self.deadline = deadline
    }

    private struct ForYouPayload: Encodable {
        let operationName = "SuwaRecsForYou"
        // metas(condition:) gives an empty list for a key that doesn't exist (meta(key:) gives an error)
        let query = """
            query SuwaRecsForYou {
              recs: metas(condition: {key: "\(SuwayomiRecs.forYouKey)"}) {
                nodes { key value }
              }
              reserva: metas(condition: {key: "\(SuwayomiRecs.reserveKey)"}) {
                nodes { key value }
              }
              estado: metas(condition: {key: "\(SuwayomiRecs.statusKey)"}) {
                nodes { key value }
              }
              descartes: metas(filter: {key: {startsWith: "\(SuwayomiDiscardCodec.prefix)"}}) {
                nodes { key value }
              }
            }
            """
    }

    private struct RelatedPayload: Encodable {
        let operationName = "SuwaRecsRelated"
        let variables: Variables
        let query = """
            query SuwaRecsRelated($mangaId: Int!) {
              manga(id: $mangaId) {
                meta { key value }
              }
            }
            """

        struct Variables: Encodable {
            let mangaId: Int
        }
    }

    private struct MangasPayload: Encodable {
        let operationName = "SuwaRecsMangas"
        let variables: Variables
        let query = """
            query SuwaRecsMangas($ids: [Int!]!) {
              mangas(filter: {id: {in: $ids}}) {
                nodes { id title thumbnailUrl inLibrary sourceId source { displayName } }
              }
            }
            """

        struct Variables: Encodable {
            let ids: [Int]
        }
    }

    /// Everything «Para ti» needs in one query (R7): list, reserve, state and the discards.
    func forYouRead() async throws -> SuwayomiRecs.ForYouRead {
        try await SuwayomiRecs.withDeadline(deadline) { [self] in
            let baseUrl = try helper.getConfiguredServer()
            let response: SuwayomiRecs.ForYouResponse = try await helper.request(body: ForYouPayload(), timeout: deadline)
            // an answer with errors, or without the list's nodes, is a failure and not «no recommendations» (A3)
            guard let recsNodes = response.data?.recs?.nodes else { throw SourceError.networkError }
            let list = SuwayomiRecs.decode(recsNodes.first?.value)
            let reserve = SuwayomiRecs.decode(response.data?.reserva?.nodes?.first?.value)
            // R2: a reserve of another night is not this list's
            let published = list.at != nil && reserve.at == list.at
            let status = SuwayomiRecs.decodeStatus(response.data?.estado?.nodes?.first?.value)
            let reserveItems = published ? reserve.items : []
            let entries = try await resolve(list.items + reserveItems, baseUrl: baseUrl, excluding: nil)
            let listIds = Set(list.items.map(\.mangaId))
            let result = SuwayomiRecs.ForYouResult(
                at: list.at,
                entries: entries.filter { listIds.contains($0.mangaId) },
                status: status,
                reserve: entries.filter { !listIds.contains($0.mangaId) },
                reservePublished: published
            )
            // a missing answer is not «none» (R10): nil keeps the last known discards
            let discards = response.data?.descartes?.nodes.map { nodes in
                nodes.compactMap { node in node.key.flatMap { SuwayomiDiscardCodec.decode(key: $0, value: node.value) } }
            }
            return .init(result: result, discards: discards)
        }
    }

    func forYou() async throws -> SuwayomiRecs.ForYouResult {
        try await forYouRead().result
    }

    func related(mangaId: Int) async throws -> [SuwayomiRecs.Entry] {
        try await SuwayomiRecs.withDeadline(deadline) { [self] in
            let baseUrl = try helper.getConfiguredServer()
            let response: SuwayomiRecs.RelatedResponse = try await helper.request(
                body: RelatedPayload(variables: .init(mangaId: mangaId)),
                timeout: deadline
            )
            guard let meta = response.data?.manga?.meta else { throw SourceError.networkError } // A3
            let value = meta.first { $0.key == SuwayomiRecs.relatedKey }?.value
            let list = SuwayomiRecs.decode(value)
            return try await resolve(list.items, baseUrl: baseUrl, excluding: mangaId)
        }
    }

    /// Titles and covers of the items, in one query (none when there are no items).
    private func resolve(_ items: [SuwayomiRecs.Item], baseUrl: URL, excluding: Int?) async throws -> [SuwayomiRecs.Entry] {
        let ids = items.map(\.mangaId).filter { $0 != excluding }
        guard !ids.isEmpty else { return [] }
        let response: SuwayomiRecs.MangasResponse = try await helper.request(
            body: MangasPayload(variables: .init(ids: ids)),
            timeout: deadline
        )
        guard let nodes = response.data?.mangas?.nodes else { throw SourceError.networkError } // A3
        return SuwayomiRecs.entries(
            items: items,
            nodes: nodes,
            parentKey: parentKey,
            baseUrl: baseUrl,
            excluding: excluding
        )
    }
}

/// Memory cache per session plus a copy in Caches/ (shown when the server can't be read).
actor SuwayomiRecsCache {
    static let shared = SuwayomiRecsCache(
        directory: FileManager.default.cachesDirectory.appendingPathComponent("SuwayomiRecs", isDirectory: true)
    )

    private let directory: URL?
    private var values: [String: Data] = [:]

    /// `directory` nil: memory only (tests).
    init(directory: URL?) {
        self.directory = directory
    }

    private func fileUrl(_ key: String) -> URL? {
        directory?.appendingPathComponent("\(key.directoryName.replacingOccurrences(of: "|", with: "_")).json")
    }

    /// Read in this session.
    func memory<T: Decodable & Sendable>(_ key: String) -> T? {
        values[key].flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    /// Read in an earlier session (Caches/).
    func stored<T: Decodable & Sendable>(_ key: String) -> T? {
        if let value: T = memory(key) { return value }
        guard let url = fileUrl(key), let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    func set<T: Encodable & Sendable>(_ value: T, for key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        values[key] = data
        if let directory, let url = fileUrl(key) {
            directory.createDirectory()
            try? data.write(to: url, options: .atomic)
        }
    }

    func removeAll() {
        values.removeAll()
    }

    /// One entry, in memory and in Caches/ (the list of a server that is no longer the one in use).
    func remove(_ key: String) {
        values[key] = nil
        if let url = fileUrl(key) { try? FileManager.default.removeItem(at: url) }
    }
}
