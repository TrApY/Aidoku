//
//  SuwayomiTagSearch.swift
//  Aidoku
//
//  SUWA-46: what is asked to the server when a tag is pressed: the filters of the sources, a search of one source
//  with its genre filter and no text (R2), and what the server already knows of a source with that tag (R5).
//

import AidokuRunner
import Foundation

/// A manga of a tag search.
struct SuwayomiTagEntry: Equatable, Identifiable, Sendable {
    let mangaId: Int
    let sourceKey: String
    let title: String
    let cover: String?
    let inLibrary: Bool

    var id: String { "\(sourceKey)|\(mangaId)" }

    var manga: AidokuRunner.Manga {
        .init(sourceKey: sourceKey, key: "\(mangaId)", title: title, cover: cover)
    }
}

/// One page of a search with the filter.
struct SuwayomiTagPage: Equatable, Sendable {
    let entries: [SuwayomiTagEntry]
    let hasNextPage: Bool
}

struct SuwayomiTagSearchApi: Sendable {
    let parentKey: String
    let helper: SuwayomiHelper
    /// R6: a source's search has this long, counted from when it STARTS (waiting for a turn doesn't count).
    let deadline: TimeInterval
    let limiter: SuwayomiSearchLimiter

    init(
        parentKey: String,
        transport: SuwayomiHelper.Transport? = nil,
        deadline: TimeInterval = SuwayomiServerSources.searchSourceTimeout,
        limiter: SuwayomiSearchLimiter? = nil
    ) {
        self.parentKey = parentKey
        self.helper = SuwayomiHelper(sourceKey: parentKey, transport: transport)
        self.deadline = deadline
        self.limiter = limiter ?? SuwayomiSearchLimiter.shared(for: parentKey)
    }

    private struct FiltersPayload: Encodable {
        let operationName = "SuwaTagFilters"
        let query = """
            query SuwaTagFilters {
              sources {
                nodes {
                  id
                  filters {
                    __typename
                    ... on HeaderFilter { name }
                    ... on SelectFilter { name values }
                    ... on GroupFilter {
                      name
                      filters {
                        __typename
                        ... on CheckBoxFilter { name }
                        ... on TriStateFilter { name }
                        ... on SelectFilter { name values }
                      }
                    }
                  }
                }
              }
            }
            """
    }

    private struct FetchPayload: Encodable {
        let operationName = "FetchSourceMangaByTag"
        let variables: Variables
        let query = """
            mutation FetchSourceMangaByTag($source: LongString!, $type: FetchSourceMangaType!, $page: Int!, $filters: [FilterChangeInput!]) {
              fetchSourceManga(input: {source: $source, type: $type, page: $page, filters: $filters}) {
                mangas {
                  id
                  title
                  thumbnailUrl
                  inLibrary
                }
                hasNextPage
              }
            }
            """

        struct Variables: Encodable {
            let source: String
            let type = "SEARCH"
            let page: Int
            let filters: [SuwayomiFilterChange]
        }
    }

    private struct KnownPayload: Encodable {
        let operationName = "SuwaTagKnown"
        let variables: Variables
        let query = """
            query SuwaTagKnown($filter: MangaFilterInput!) {
              mangas(filter: $filter) {
                nodes { id title thumbnailUrl inLibrary genre }
              }
            }
            """

        struct Variables: Encodable {
            let filter: SuwayomiMangaFilterInput
        }
    }

    private struct FiltersResponse: Decodable {
        let data: DataContainer

        struct DataContainer: Decodable {
            let sources: Sources
        }

        struct Sources: Decodable {
            let nodes: [Node]
        }

        struct Node: Decodable {
            let id: String
            let filters: [SuwayomiSourceFilter]
        }
    }

    private struct KnownResponse: Decodable {
        let data: DataContainer

        struct DataContainer: Decodable {
            let mangas: Connection
        }

        struct Connection: Decodable {
            let nodes: [SuwayomiMangaNode]
        }
    }

    private func entries(_ nodes: [SuwayomiMangaNode], serverSourceId: String, baseUrl: URL) -> [SuwayomiTagEntry] {
        let sourceKey = SuwayomiServerSourceConfig.key(parentKey: parentKey, serverSourceId: serverSourceId)
        return nodes.compactMap { node in
            guard let id = node.id, let title = node.title, !title.isEmpty else { return nil }
            return SuwayomiTagEntry(
                mangaId: id,
                sourceKey: sourceKey,
                title: title,
                cover: node.thumbnailUrl.flatMap { URL(string: $0, relativeTo: baseUrl)?.absoluteString },
                inLibrary: node.inLibrary ?? false
            )
        }
    }

    /// The filters of every source of the server (R4: one query when the screen opens).
    func loadFilters() async throws -> [String: [SuwayomiSourceFilter]] {
        try await SuwayomiRecs.withDeadline(SuwayomiServerSources.sourcesTimeout) { [self] in
            let response: FiltersResponse = try await helper.request(body: FiltersPayload(), timeout: SuwayomiServerSources.sourcesTimeout)
            return Dictionary(response.data.sources.nodes.map { ($0.id, $0.filters) }, uniquingKeysWith: { first, _ in first })
        }
    }

    /// `type: SEARCH`, no `query`, with `filters` (R2). Page 1 is the first. The deadline starts when the
    /// search gets its turn in the limiter (R6).
    func fetch(serverSourceId: String, change: SuwayomiFilterChange, page: Int) async throws -> SuwayomiTagPage {
        try await limiter.run { [self] in
            try await SuwayomiRecs.withDeadline(deadline) { [self] in
                let baseUrl = try helper.getConfiguredServer()
                let response: SuwayomiFetchSourceMangaResponse = try await helper.request(
                    body: FetchPayload(variables: .init(source: serverSourceId, page: page, filters: [change])),
                    timeout: deadline
                )
                let result = response.data.fetchSourceManga
                return SuwayomiTagPage(
                    entries: entries(result.mangas, serverSourceId: serverSourceId, baseUrl: baseUrl),
                    hasNextPage: result.hasNextPage
                )
            }
        }
    }

    /// What the server already knows of a source with that tag (R5), the whole list.
    func known(serverSourceId: String, tag: String) async throws -> [SuwayomiTagEntry] {
        let patterns = Self.likePatterns(for: tag)
        guard !patterns.isEmpty else { return [] }
        let filter = SuwayomiMangaFilterInput(
            and: [
                .init(sourceId: .equalTo(serverSourceId)),
                .init(or: patterns.map { .init(genre: .likeInsensitive($0)) })
            ]
        )
        return try await limiter.run { [self] in
            try await SuwayomiRecs.withDeadline(deadline) { [self] in
                let baseUrl = try helper.getConfiguredServer()
                let response: KnownResponse = try await helper.request(body: KnownPayload(variables: .init(filter: filter)), timeout: deadline)
                // the pattern is wide on purpose: the canonical genre decides («Magia» isn't «Magia negra»)
                let matching = response.data.mangas.nodes.filter { node in
                    (node.genre ?? []).contains { SuwayomiGenres.same($0, tag) }
                }
                return entries(matching, serverSourceId: serverSourceId, baseUrl: baseUrl)
            }
        }
    }

    /// The `like` patterns of the spellings of a tag. Vowels and `n` are `_` (so «ó»/«o» and «ñ»/«n» both match) and
    /// spaces, hyphens and slashes are `%` (the database keeps «Puto-Amo», the spelling is «puto amo»). The canonical
    /// genre checked afterwards drops whatever is too much, as «Magia negra» for «Magia» (SUWA-46 R5, A1).
    static func likePatterns(for tag: String) -> [String] {
        SuwayomiGenres.spellings(of: tag).map { spelling in
            "%" + String(spelling.map { character -> Character in
                if "aeioun".contains(character) { return "_" }
                return character == " " ? "%" : character
            }) + "%"
        }
    }
}
