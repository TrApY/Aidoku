//
//  TagMoreTests.swift
//  AidokuTests
//
//  SUWA-46 point 9 (D7, R2, R11): «Ver más» asks for page 2 with the same filter; what the server knows and the
//  library are cut in local pages.
//

import AidokuRunner
import Foundation
import Testing

@testable import Aidoku

@MainActor
@Suite(.serialized) struct TagMoreTests {
    let key = "suwayomi.tags-t9"
    let server = SuwayomiFakeServer()

    private func entry(_ id: Int) -> TagSearchEntry {
        .init(sourceKey: "\(key).\(TagFixture.olympus)", key: "\(id)", title: "Manga \(id)", cover: nil, inLibrary: false)
    }

    private func api(deadline: TimeInterval = 30) -> SuwayomiTagSearchApi {
        RecsFixture.setServer(key)
        return SuwayomiTagSearchApi(parentKey: key, transport: server.transport, deadline: deadline, limiter: SuwayomiSearchLimiter())
    }

    private let change = SuwayomiFilterChange(position: 1, selectState: 17)

    // MARK: Filter pages

    @Test func theNextPageIsPageTwoWithTheSameFilterAndTypeSearch() async throws {
        defer { RecsFixture.clearServer(key) }
        server.respond("FetchSourceMangaByTag", .success(TagApiFixture.page([3, 4], source: TagFixture.olympus, hasNext: true)))
        let model = TagMoreModel(
            kind: .filter(serverSourceId: TagFixture.olympus, change: change, api: api()),
            firstEntries: [entry(1), entry(2)], hasMore: true
        )
        #expect(model.entries.map(\.key) == ["1", "2"])
        await model.loadMore()
        #expect(model.entries.map(\.key) == ["1", "2", "3", "4"])
        #expect(model.hasMore)
        await model.loadMore()
        let sent = server.variables("FetchSourceMangaByTag")
        #expect(sent.map { $0["page"] as? Int } == [2, 3])
        #expect(sent.allSatisfy { $0["type"] as? String == "SEARCH" && $0["source"] as? String == TagFixture.olympus })
        #expect(sent.allSatisfy { ($0["filters"] as? [[String: Int]]) == [["position": 1, "selectState": 17]] })
        #expect(sent.allSatisfy { $0["query"] == nil || $0["query"] is NSNull })
    }

    @Test func theLastPageEndsTheGridAndRepeatedMangaAreNotDuplicated() async {
        defer { RecsFixture.clearServer(key) }
        server.respond("FetchSourceMangaByTag", .success(TagApiFixture.page([2, 3], source: TagFixture.olympus, hasNext: false)))
        let model = TagMoreModel(
            kind: .filter(serverSourceId: TagFixture.olympus, change: change, api: api()),
            firstEntries: [entry(1), entry(2)], hasMore: true
        )
        await model.loadMore()
        #expect(model.entries.map(\.key) == ["1", "2", "3"])
        #expect(!model.hasMore)
        await model.loadMore()
        #expect(server.count("FetchSourceMangaByTag") == 1)
    }

    @Test func aFailedPageKeepsTheEntriesAndCanBeTriedAgain() async {
        defer { RecsFixture.clearServer(key) }
        server.respond("FetchSourceMangaByTag", .failure(URLError(.timedOut)), .success(TagApiFixture.page([3], source: TagFixture.olympus)))
        let model = TagMoreModel(
            kind: .filter(serverSourceId: TagFixture.olympus, change: change, api: api()),
            firstEntries: [entry(1), entry(2)], hasMore: true
        )
        await model.loadMore()
        #expect(model.loadFailed)
        #expect(model.entries.map(\.key) == ["1", "2"])
        #expect(model.hasMore)
        await model.loadMore()
        #expect(!model.loadFailed)
        #expect(model.entries.map(\.key) == ["1", "2", "3"])
        #expect(server.variables("FetchSourceMangaByTag").map { $0["page"] as? Int } == [2, 2])
    }

    @Test func twoCallsAtOnceAskForOnePage() async {
        defer { RecsFixture.clearServer(key) }
        server.respond("FetchSourceMangaByTag", delay: 0.2, .success(TagApiFixture.page([3], source: TagFixture.olympus, hasNext: true)))
        let model = TagMoreModel(
            kind: .filter(serverSourceId: TagFixture.olympus, change: change, api: api()),
            firstEntries: [entry(1)], hasMore: true
        )
        async let first: Void = model.loadMore()
        async let second: Void = model.loadMore()
        _ = await (first, second)
        #expect(server.count("FetchSourceMangaByTag") == 1)
    }

    // MARK: Local pages

    @Test func whatTheServerKnowsAndTheLibraryArePagedWithoutTheNetwork() async {
        let all = (1...70).map(entry)
        let model = TagMoreModel(kind: .local(all), firstEntries: Array(all.prefix(12)), hasMore: true, pageSize: 30)
        #expect(model.entries.count == 30) // the grid shows a whole page from the start
        #expect(model.hasMore)
        await model.loadMore()
        #expect(model.entries.count == 60)
        await model.loadMore()
        #expect(model.entries.count == 70)
        #expect(!model.hasMore)
        #expect(model.entries.map(\.key) == all.map(\.key))
        #expect(server.count("FetchSourceMangaByTag") == 0)
    }

    // MARK: From the screen's model

    @Test func theRowsWithMoreGiveAGridAndTheOthersNone() async throws {
        defer { RecsFixture.clearServer(key) }
        server.respond("SuwaTagFilters", .success(try TagApiFixture.filtersAnswer()))
        let first = TagApiFixture.page([1, 2], source: TagFixture.olympus, hasNext: true)
        server.respond("FetchSourceMangaByTag", source: TagFixture.olympus, .success(first), .success(TagApiFixture.page([3], source: TagFixture.olympus)))
        server.respond("FetchSourceMangaByTag", source: TagFixture.nexus, .success(TagApiFixture.page([9], source: TagFixture.nexus)))
        server.respond("SuwaTagKnown", .success(TagApiFixture.known((100..<120).map { ($0, ["Magia"]) })))
        RecsFixture.setServer(key)
        let limiter = SuwayomiSearchLimiter()
        let library = (1...15).map { AidokuRunner.Manga(sourceKey: "\(key).\(TagFixture.olympus)", key: "\($0)", title: "Lib \($0)", tags: ["Magia"]) }
        let sources: [TagSearchSource] = [TagFixture.olympus, TagFixture.nexus, TagFixture.insanos].map {
            .init(key: "\(key).\($0)", name: $0, parentKey: key, serverSourceId: $0, imageUrl: nil)
        }
        let model = TagSearchModel(
            tag: "Magia", originSourceKey: nil, sources: { sources }, library: { library },
            api: { [key, server] _ in SuwayomiTagSearchApi(parentKey: key, transport: server.transport, deadline: 30, limiter: limiter) },
            previewCount: 12
        )
        model.start()
        try await eventually("every row ended") { !model.rows.isEmpty && !model.rows.contains { $0.state == .loading } }
        // Olympus has a next page; Nexus doesn't
        let olympus = try #require(model.moreModel(for: "\(key).\(TagFixture.olympus)"))
        #expect(olympus.entries.map(\.key) == ["1", "2"])
        await olympus.loadMore()
        #expect(olympus.entries.map(\.key) == ["1", "2", "3"])
        #expect(model.moreModel(for: "\(key).\(TagFixture.nexus)") == nil)
        // what the server knows (20) and the library (15) show 12 and have the rest in the grid
        let known = try #require(model.moreModel(for: "\(key).\(TagFixture.insanos)"))
        #expect(known.entries.count == 20)
        let lib = try #require(model.moreModel(for: TagSearchModel.libraryRowId))
        #expect(lib.entries.count == 15)
        #expect(!lib.hasMore)
        #expect(model.moreModel(for: "no-such-row") == nil)
    }

    // MARK: A5 · closing

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    private func slowTransport(operation: String, cancelled: Flag, started: Flag) -> SuwayomiHelper.Transport {
        { [server] request in
            if SuwayomiFakeServer.operation(of: request) == operation {
                started.set()
                do { try await Task.sleep(nanoseconds: 20_000_000_000) } catch {
                    cancelled.set()
                    throw error
                }
            }
            return try await server.transport(request)
        }
    }

    @Test func closingTheGridCancelsItsPageAndFreesTheSlot() async throws {
        defer { RecsFixture.clearServer(key) }
        RecsFixture.setServer(key)
        let cancelled = Flag()
        let started = Flag()
        let limiter = SuwayomiSearchLimiter(limit: 1)
        let api = SuwayomiTagSearchApi(
            parentKey: key, transport: slowTransport(operation: "FetchSourceMangaByTag", cancelled: cancelled, started: started),
            deadline: 30, limiter: limiter
        )
        var model: TagMoreModel? = TagMoreModel(
            kind: .filter(serverSourceId: TagFixture.olympus, change: change, api: api), firstEntries: [entry(1)], hasMore: true
        )
        model?.startLoadMore()
        try await eventually("the page is on its way") { started.isSet }
        #expect(!cancelled.isSet)
        model = nil // the grid is closed
        try await eventually("the page was cancelled") { cancelled.isSet }
        // the slot is free again: another search gets in at once (the only slot was the page's)
        let free = Flag()
        Task { try? await limiter.run { free.set() } }
        try await eventually("the slot is free") { free.isSet }
    }

    /// B2: the header of the row only asks whether there is more; the grid's model is made by the button, so
    /// nothing in the screen below holds it once the grid is closed.
    @Test func theGridOfARowIsMadeByTheButtonAndReleasedWhenClosed() async throws {
        defer { RecsFixture.clearServer(key) }
        server.respond("SuwaTagFilters", .success(try TagApiFixture.filtersAnswer()))
        server.respond("FetchSourceMangaByTag", source: TagFixture.olympus, .success(TagApiFixture.page([1, 2], source: TagFixture.olympus, hasNext: true)))
        RecsFixture.setServer(key)
        let cancelled = Flag()
        let started = Flag()
        let slow: SuwayomiHelper.Transport = { [server] request in
            let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
            if SuwayomiFakeServer.operation(of: request) == "FetchSourceMangaByTag", body.contains("\"page\":2") {
                started.set()
                do { try await Task.sleep(nanoseconds: 20_000_000_000) } catch {
                    cancelled.set()
                    throw error
                }
            }
            return try await server.transport(request)
        }
        let limiter = SuwayomiSearchLimiter()
        let source = TagSearchSource(key: "\(key).\(TagFixture.olympus)", name: "Olympus", parentKey: key, serverSourceId: TagFixture.olympus, imageUrl: nil)
        let search = TagSearchModel(
            tag: "Magia", originSourceKey: nil, sources: { [source] }, library: { [] },
            api: { [key] _ in SuwayomiTagSearchApi(parentKey: key, transport: slow, deadline: 30, limiter: limiter) }
        )
        search.start()
        try await eventually("the row ended") { search.rows.count == 2 && search.rows.allSatisfy { $0.state != .loading } }
        // the header is painted (and kept, as the screen keeps what it drew)
        let button = try #require(search.moreButton(for: source.key))
        #expect(search.moreButton(for: "\(key).nothing") == nil)
        // the button is pressed: the grid's model is born now
        weak var weakGrid: TagMoreModel?
        do {
            var grid = try #require(button.open())
            weakGrid = grid
            grid.startLoadMore()
            try await eventually("the page is on its way") { started.isSet }
            grid = TagMoreModel(kind: .local([]), firstEntries: [], hasMore: false) // the screen lets go of it
        }
        try await eventually("the page was cancelled", timeout: .seconds(3)) { cancelled.isSet }
        #expect(weakGrid == nil)
        // and the slot is free
        let free = Flag()
        Task { try? await limiter.run { free.set() } }
        try await eventually("the slot is free") { free.isSet }
        withExtendedLifetime(button) {}
    }

    @Test func theStartedPageStillLoadsWhenTheGridStaysOpen() async throws {
        defer { RecsFixture.clearServer(key) }
        server.respond("FetchSourceMangaByTag", delay: 0.1, .success(TagApiFixture.page([3], source: TagFixture.olympus)))
        let model = TagMoreModel(
            kind: .filter(serverSourceId: TagFixture.olympus, change: change, api: api()), firstEntries: [entry(1)], hasMore: true
        )
        model.startLoadMore()
        model.startLoadMore() // twice: one page
        try await eventually("the page arrived") { model.entries.count == 2 }
        #expect(server.count("FetchSourceMangaByTag") == 1)
    }

    // MARK: A12 · repeated ids

    @Test func theFirstPageOfTheGridHasNoRepeatedIds() async throws {
        defer { RecsFixture.clearServer(key) }
        server.respond("SuwaTagFilters", .success(try TagApiFixture.filtersAnswer()))
        server.respond("FetchSourceMangaByTag", .success(TagApiFixture.page([1, 2, 1, 3, 2], source: TagFixture.olympus, hasNext: true)))
        RecsFixture.setServer(key)
        let limiter = SuwayomiSearchLimiter()
        let source = TagSearchSource(key: "\(key).\(TagFixture.olympus)", name: "Olympus", parentKey: key, serverSourceId: TagFixture.olympus, imageUrl: nil)
        let model = TagSearchModel(
            tag: "Magia", originSourceKey: nil, sources: { [source] }, library: { [] },
            api: { [key, server] _ in SuwayomiTagSearchApi(parentKey: key, transport: server.transport, deadline: 30, limiter: limiter) }
        )
        model.start()
        try await eventually("the row ended") { model.rows.count == 2 && model.rows.allSatisfy { $0.state != .loading } }
        let row = try #require(model.rows.last)
        #expect(row.state.entries.map(\.key) == ["1", "2", "3"])
        let grid = try #require(model.moreModel(for: row.id))
        #expect(grid.entries.map(\.key) == ["1", "2", "3"])
    }

    @Test func theGridDoesNotRepeatIdsInLocalPagesEither() {
        let all = [1, 2, 2, 3, 1].map(entry)
        let model = TagMoreModel(kind: .local(all), firstEntries: all, hasMore: true, pageSize: 30)
        #expect(model.entries.map(\.key) == ["1", "2", "3"])
        #expect(!model.hasMore)
    }

    @Test func theTextOfTheButtonIsVerMas() {
        #expect(spanishText("VIEW_MORE") == "Ver más")
    }
}
