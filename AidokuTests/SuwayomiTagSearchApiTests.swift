//
//  SuwayomiTagSearchApiTests.swift
//  AidokuTests
//
//  SUWA-46 point 7 (R2, R5, R6): the search of a source with its genre filter and no text, the query to what the
//  server already knows, and the limiter that can be cancelled and counts the 30 s from the start.
//

import AidokuRunner
import Foundation
import Testing

@testable import Aidoku

enum TagApiFixture {
    static func filtersAnswer() throws -> Data {
        try TagFixture.data("suwayomi-source-filters", "json")
    }

    static func page(_ ids: [Int], source: String, hasNext: Bool = false, inLibrary: Set<Int> = []) -> Data {
        let nodes = ids.map {
            #"{"id":\#($0),"title":"Manga \#($0)","thumbnailUrl":"/api/v1/manga/\#($0)/thumbnail","inLibrary":\#(inLibrary.contains($0))}"#
        }.joined(separator: ",")
        return Data(#"{"data":{"fetchSourceManga":{"mangas":[\#(nodes)],"hasNextPage":\#(hasNext)}}}"#.utf8)
    }

    static func known(_ nodes: [(Int, [String])]) -> Data {
        let body = nodes.map { id, genres in
            let list = genres.map { "\"\($0)\"" }.joined(separator: ",")
            return #"{"id":\#(id),"title":"Manga \#(id)","thumbnailUrl":"/api/v1/manga/\#(id)/thumbnail","inLibrary":false,"genre":[\#(list)]}"#
        }.joined(separator: ",")
        return Data(#"{"data":{"mangas":{"nodes":[\#(body)]}}}"#.utf8)
    }
}

@Suite(.serialized) struct SuwayomiTagSearchApiTests {
    let key = "suwayomi.tags-t7"
    let server = SuwayomiFakeServer()

    private func api(deadline: TimeInterval = 30, limiter: SuwayomiSearchLimiter = SuwayomiSearchLimiter()) -> SuwayomiTagSearchApi {
        RecsFixture.setServer(key)
        return SuwayomiTagSearchApi(parentKey: key, transport: server.transport, deadline: deadline, limiter: limiter)
    }

    private func json(_ value: Any) -> NSObject {
        (try? JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed), options: .fragmentsAllowed)) as? NSObject ?? NSNull()
    }

    // MARK: R2 · its own request

    @Test func theSearchIsATypeSearchWithoutQueryAndWithTheFilters() async throws {
        defer { RecsFixture.clearServer(key) }
        server.respond("FetchSourceMangaByTag", .success(TagApiFixture.page([1, 2], source: TagFixture.olympus, hasNext: true, inLibrary: [2])))
        let result = try await api().fetch(serverSourceId: TagFixture.olympus, change: .init(position: 1, selectState: 4), page: 1)
        #expect(result.entries.map(\.mangaId) == [1, 2])
        #expect(result.entries.map(\.inLibrary) == [false, true])
        #expect(result.hasNextPage)
        #expect(result.entries.first?.sourceKey == "\(key).\(TagFixture.olympus)")
        #expect(result.entries.first?.cover == "\(RecsFixture.server)/api/v1/manga/1/thumbnail")
        let sent = try #require(server.variables("FetchSourceMangaByTag").first)
        #expect(sent["source"] as? String == TagFixture.olympus)
        #expect(sent["type"] as? String == "SEARCH")
        #expect(sent["page"] as? Int == 1)
        #expect(sent["query"] == nil || sent["query"] is NSNull)
        #expect(json(try #require(sent["filters"])) == json([["position": 1, "selectState": 4]]))
    }

    @Test func thePageTwoKeepsTheSameFilter() async throws {
        defer { RecsFixture.clearServer(key) }
        server.respond("FetchSourceMangaByTag", .success(TagApiFixture.page([3], source: TagFixture.cerberus)))
        let change = SuwayomiFilterChange(position: 7, groupChange: .init(position: 4, triState: "INCLUDE"))
        _ = try await api().fetch(serverSourceId: TagFixture.cerberus, change: change, page: 1)
        _ = try await api().fetch(serverSourceId: TagFixture.cerberus, change: change, page: 2)
        let sent = server.variables("FetchSourceMangaByTag")
        #expect(sent.map { $0["page"] as? Int } == [1, 2])
        #expect(sent.allSatisfy { $0["type"] as? String == "SEARCH" })
        let expected = json([["position": 7, "groupChange": ["position": 4, "triState": "INCLUDE"]]])
        #expect(sent.allSatisfy { json($0["filters"] as Any) == expected })
    }

    @Test func theSearchIsNotTheGlobalOneNorThePopularListing() async throws {
        defer { RecsFixture.clearServer(key) }
        server.respond("FetchSourceMangaByTag", .success(TagApiFixture.page([1], source: TagFixture.olympus)))
        _ = try await api().fetch(serverSourceId: TagFixture.olympus, change: .init(position: 1, selectState: 4), page: 1)
        #expect(server.count("FetchSourceManga") == 0) // the one of getSearchMangaList ignores the filters
        #expect(server.variables("FetchSourceMangaByTag").first?["type"] as? String != "POPULAR")
    }

    @Test func aSourceThatAnswersWithErrorsFails() async {
        defer { RecsFixture.clearServer(key) }
        server.respond("FetchSourceMangaByTag", .success(DiscardFixture.errors))
        await #expect(throws: (any Error).self) {
            _ = try await api().fetch(serverSourceId: TagFixture.olympus, change: .init(position: 1, selectState: 4), page: 1)
        }
    }

    // MARK: Filters (R4)

    @Test func theFiltersOfAllTheSourcesAreAskedInOneQuery() async throws {
        defer { RecsFixture.clearServer(key) }
        server.respond("SuwaTagFilters", .success(try TagApiFixture.filtersAnswer()))
        let all = try await api().loadFilters()
        #expect(server.count("SuwaTagFilters") == 1)
        #expect(all[TagFixture.olympus]?.count == 2)
        #expect(all[TagFixture.insanos]?.isEmpty == true)
        #expect(all.count == 10)
    }

    @Test func filtersThatCouldNotBeReadAreAFailureNotEmpty() async {
        defer { RecsFixture.clearServer(key) }
        for answer in [DiscardFixture.errors, Data(#"{"data":{}}"#.utf8), Data(#"{"data":{"sources":null}}"#.utf8)] {
            server.respond("SuwaTagFilters", .success(answer))
            await #expect(throws: (any Error).self) { _ = try await api().loadFilters() }
        }
    }

    // MARK: R5 · what the server already knows

    @Test func thePatternsReplaceVowelsAndNAndSeparatorsAreAnyText() {
        #expect(SuwayomiTagSearchApi.likePatterns(for: "Aventura") == ["%_v__t_r_%", "%_dv__t_r_%", "%_v__t_r_s%"])
        #expect(SuwayomiTagSearchApi.likePatterns(for: "Acción") == ["%_cc___%", "%_ct___%", "%_ccc___%"])
        #expect(SuwayomiTagSearchApi.likePatterns(for: "Puto-Amo") == ["%p_t_%_m_%"])
    }

    /// A simulation of SQL `LIKE` without case: `%` is any text, `_` is one character (A1).
    private func like(_ pattern: String, _ text: String) -> Bool {
        var regex = "(?i)^"
        for character in pattern {
            switch character {
                case "%": regex += ".*"
                case "_": regex += "."
                default: regex += NSRegularExpression.escapedPattern(for: String(character))
            }
        }
        return text.range(of: regex + "$", options: .regularExpression) != nil
    }

    /// What the database would return for `tag` among genres as the sources write them, then the app's canonical check.
    private func found(_ tag: String, among genres: [String]) -> [String] {
        let patterns = SuwayomiTagSearchApi.likePatterns(for: tag)
        return genres
            .filter { genre in patterns.contains { like($0, genre) } }
            .filter { SuwayomiGenres.same($0, tag) }
    }

    @Test func theAppliedPatternsFindTheGenresWithSignsAndAccents() {
        #expect(found("Puto-Amo", among: ["Puto-Amo", "Magia"]) == ["Puto-Amo"])
        #expect(found("Sci-fi", among: ["Sci-fi", "Sci Fi", "Acción"]) == ["Sci-fi", "Sci Fi"])
        #expect(found("Anti-heroe", among: ["Anti-heroe", "Anti-héroe", "Anti heroe"]) == ["Anti-heroe", "Anti-héroe", "Anti heroe"])
        #expect(found("Casada/o", among: ["Casada/o", "Casada"]) == ["Casada/o"])
        #expect(found("Niños", among: ["Niños", "Ninos", "Niñas"]) == ["Niños", "Ninos"])
        #expect(found("Magia", among: ["Magia", "magia", "Magia "]) == ["Magia", "magia", "Magia "])
        #expect(found("Acción", among: ["Acción", "Accion", "Action", "Aventura"]) == ["Acción", "Accion", "Action"])
        #expect(found("Vida Escolar", among: ["Vida Escolar", "Vida escolar", "Escolar"]) == ["Vida Escolar", "Vida escolar", "Escolar"])
    }

    @Test func theCanonicalCheckLeavesOutMagiaNegraWhenSearchingMagia() {
        let patterns = SuwayomiTagSearchApi.likePatterns(for: "Magia")
        // the database does return it (the pattern is wide) ...
        #expect(patterns.contains { like($0, "Magia negra") })
        // ... and the app drops it
        #expect(found("Magia", among: ["Magia negra", "Magia"]) == ["Magia"])
    }

    @Test func theQueryIsAndOfTheSourceAndTheOrOfTheForms() async throws {
        defer { RecsFixture.clearServer(key) }
        server.respond("SuwaTagKnown", .success(TagApiFixture.known([])))
        _ = try await api().known(serverSourceId: TagFixture.olympus, tag: "Aventura")
        let sent = try #require(server.variables("SuwaTagKnown").first)
        let expected: [String: Any] = [
            "and": [
                ["sourceId": ["equalTo": TagFixture.olympus]],
                ["or": [
                    ["genre": ["likeInsensitive": "%_v__t_r_%"]],
                    ["genre": ["likeInsensitive": "%_dv__t_r_%"]],
                    ["genre": ["likeInsensitive": "%_v__t_r_s%"]]
                ]]
            ]
        ]
        // the whole structure, not just that an `and` is there (an `or` at the same level as `sourceId` is the bug)
        #expect(json(try #require(sent["filter"])) == json(expected))
    }

    @Test func onlyTheMangaWithTheCanonicalGenreAreKept() async throws {
        defer { RecsFixture.clearServer(key) }
        server.respond("SuwaTagKnown", .success(TagApiFixture.known([
            (1, ["Magia", "Acción"]),
            (2, ["Magia negra"]),
            (3, ["magia"]),
            (4, ["Fantasía", "Magia "]),
            (5, [])
        ])))
        let entries = try await api().known(serverSourceId: TagFixture.insanos, tag: "Magia")
        #expect(entries.map(\.mangaId) == [1, 3, 4])
        #expect(entries.allSatisfy { $0.sourceKey == "\(key).\(TagFixture.insanos)" })
    }

    @Test func aKnownQueryWithErrorsFails() async {
        defer { RecsFixture.clearServer(key) }
        server.respond("SuwaTagKnown", .success(DiscardFixture.errors))
        await #expect(throws: (any Error).self) { _ = try await api().known(serverSourceId: TagFixture.insanos, tag: "Magia") }
    }

    // MARK: R6 · limiter

    /// B5: no bound on the wall clock. If the 30 s counted from when the search is queued, the fifth one would give up
    /// while waiting and its request would never leave; counted from its start, it leaves and gives up on its own.
    @Test func theThirtySecondsCountFromWhenTheSearchStartsNotFromWhenItWaitsForATurn() async throws {
        defer { RecsFixture.clearServer(key) }
        server.respond("FetchSourceMangaByTag", delay: 3, .success(TagApiFixture.page([1], source: TagFixture.olympus)))
        let limiter = SuwayomiSearchLimiter(limit: 4)
        let api = api(deadline: 0.4, limiter: limiter)
        let failures = EventCounter()
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<5 {
                group.addTask {
                    do {
                        _ = try await api.fetch(serverSourceId: "\(index)", change: .init(position: 1, selectState: 1), page: 1)
                    } catch {
                        failures.increment()
                    }
                }
            }
        }
        #expect(failures.count == 5)
        #expect(server.count("FetchSourceMangaByTag") == 5)
        #expect(server.maxInFlight("FetchSourceMangaByTag") <= 4)
    }

    @Test func aSearchWaitingForATurnCanBeCancelledWithoutLosingTheSlot() async throws {
        let limiter = SuwayomiSearchLimiter(limit: 1)
        let holding = EventCounter()
        let letGo = EventCounter()
        let running = Task {
            try await limiter.run {
                holding.increment()
                while letGo.count < 1 { try await Task.sleep(nanoseconds: 5_000_000) }
            }
        }
        try await eventually("the first search holds the only slot") { holding.count == 1 }
        let waiting = Task { try await limiter.run { () -> Int in 1 } }
        try await Task.sleep(nanoseconds: 50_000_000) // a negative below: the queued one must not have run
        waiting.cancel()
        await #expect(throws: CancellationError.self) { _ = try await waiting.value }
        letGo.increment()
        try await running.value
        // the slot is free again: the next one gets in at once
        let value = try await limiter.run { () -> Int in 7 }
        #expect(value == 7)
        // and none was lost: the limit is still one at a time
        let inside = EventCounter()
        let overlapped = EventCounter()
        let release = EventCounter()
        let first = Task {
            try await limiter.run {
                inside.increment()
                while release.count < 1 { try await Task.sleep(nanoseconds: 5_000_000) }
            }
        }
        try await eventually("the first holds the slot") { inside.count == 1 }
        let second = Task { try await limiter.run { overlapped.increment() } }
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(overlapped.count < 1)
        release.increment()
        try await first.value
        try await second.value
        #expect(overlapped.count == 1)
    }

    @Test func theLimitOfFourAtATimeStillHolds() async throws {
        defer { RecsFixture.clearServer(key) }
        server.respond("FetchSourceMangaByTag", delay: 0.2, .success(TagApiFixture.page([1], source: TagFixture.olympus)))
        let limiter = SuwayomiSearchLimiter()
        let api = api(limiter: limiter)
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<9 {
                group.addTask { _ = try? await api.fetch(serverSourceId: "\(index)", change: .init(position: 1, selectState: 1), page: 1) }
            }
        }
        #expect(server.count("FetchSourceMangaByTag") == 9)
        #expect(server.maxInFlight("FetchSourceMangaByTag") == 4)
    }
}
