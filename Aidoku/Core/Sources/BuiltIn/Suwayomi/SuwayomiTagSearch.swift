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

    /// The filters of every source of the server (R4: one query when the screen opens).
    func loadFilters() async throws -> [String: [SuwayomiSourceFilter]] {
        throw SourceError.networkError
    }

    /// `type: SEARCH`, no `query`, with `filters` (R2). Page 1 is the first.
    func fetch(serverSourceId: String, change: SuwayomiFilterChange, page: Int) async throws -> SuwayomiTagPage {
        throw SourceError.networkError
    }

    /// What the server already knows of a source with that tag (R5), the whole list.
    func known(serverSourceId: String, tag: String) async throws -> [SuwayomiTagEntry] {
        throw SourceError.networkError
    }

    /// The `like` patterns of the spellings of a tag: vowels are `_`, so with and without accent match (R5).
    static func likePatterns(for tag: String) -> [String] {
        []
    }
}
