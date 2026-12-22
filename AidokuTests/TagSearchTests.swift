//
//  TagSearchTests.swift
//  AidokuTests
//
//  SUWA-46 point 8 (D1, D3, D8, R3, R6, R7, R10, R11, R12): the tag search screen's model, with the real filters of
//  the 9 sources and a fake server.
//

import AidokuRunner
import Foundation
import Testing

@testable import Aidoku

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

@MainActor
@Suite(.serialized) struct TagSearchTests {
    let key = "suwayomi.tags-t8"
    let server = SuwayomiFakeServer()

    private func source(_ id: String, _ name: String) -> TagSearchSource {
        .init(key: "\(key).\(id)", name: name, parentKey: key, serverSourceId: id, imageUrl: nil)
    }

    private var sources: [TagSearchSource] {
        [
            source(TagFixture.olympus, "Olympus"), source(TagFixture.nexus, "Nexus"), source(TagFixture.emperor, "Emperor"),
            source(TagFixture.insanos, "InsanosScan"), source(TagFixture.inmortal, "Inmortal")
        ]
    }

    private func libraryManga(_ id: Int, _ title: String, tags: [String], source: String = TagFixture.olympus) -> AidokuRunner.Manga {
        .init(sourceKey: "\(key).\(source)", key: "\(id)", title: title, tags: tags)
    }

    private func model(
        tag: String = "Magia",
        origin: String? = nil,
        sources: [TagSearchSource]? = nil,
        library: [AidokuRunner.Manga] = [],
        deadline: TimeInterval = 30,
        transport: SuwayomiHelper.Transport? = nil
    ) -> TagSearchModel {
        RecsFixture.setServer(key)
        let list = sources ?? self.sources
        let limiter = SuwayomiSearchLimiter()
        let transport = transport ?? server.transport
        return TagSearchModel(
            tag: tag, originSourceKey: origin,
            sources: { list }, library: { library },
            api: { [key] _ in SuwayomiTagSearchApi(parentKey: key, transport: transport, deadline: deadline, limiter: limiter) },
            previewCount: 12
        )
    }

    /// The standard answers: filters of the 9 sources; Olympus, Nexus and Emperor filter; InsanosScan knows 2.
    private func respondStandard() throws {
        server.respond("SuwaTagFilters", .success(try TagApiFixture.filtersAnswer()))
        server.respond("FetchSourceMangaByTag", source: TagFixture.olympus, .success(TagApiFixture.page([1, 2], source: TagFixture.olympus)))
        server.respond("FetchSourceMangaByTag", source: TagFixture.nexus, .success(TagApiFixture.page([3], source: TagFixture.nexus, inLibrary: [3])))
        server.respond("FetchSourceMangaByTag", source: TagFixture.emperor, .success(TagApiFixture.page([], source: TagFixture.emperor)))
        server.respond("SuwaTagKnown", .success(TagApiFixture.known([(10, ["Magia"]), (11, ["Magia negra"]), (12, ["magia", "Acción"])])))
    }

    private func settle(_ model: TagSearchModel, timeout: TimeInterval = 5) async {
        let limit = Date().addingTimeInterval(timeout)
        while Date() < limit {
            if !model.rows.isEmpty, !model.rows.contains(where: { $0.state == .loading }) { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func row(_ model: TagSearchModel, _ id: String) -> TagSearchRow? {
        model.rows.first { $0.id == id }
    }

    private func ids(_ state: TagSearchRowState?) -> [String] {
        switch state {
            case let .library(entries, _), let .byFilter(entries, _), let .known(entries, _): entries.map(\.key)
            default: []
        }
    }

    // MARK: D3 · rows and their order

    @Test func theRowsAreLibraryThenTheOriginSourceThenTheRest() async throws {
        defer { RecsFixture.clearServer(key) }
        try respondStandard()
        let model = model(origin: "\(key).\(TagFixture.emperor)")
        model.start()
        await settle(model)
        #expect(model.rows.map(\.id) == [
            TagSearchModel.libraryRowId, "\(key).\(TagFixture.emperor)", "\(key).\(TagFixture.olympus)", "\(key).\(TagFixture.nexus)",
            "\(key).\(TagFixture.insanos)", "\(key).\(TagFixture.inmortal)"
        ])
        #expect(model.rows.first?.title == NSLocalizedString("TAG_SEARCH_LIBRARY"))
    }

    @Test func theRowsOfSourcesThatFilterShowTheirResults() async throws {
        defer { RecsFixture.clearServer(key) }
        try respondStandard()
        let model = model()
        model.start()
        await settle(model)
        #expect(ids(row(model, "\(key).\(TagFixture.olympus)")?.state) == ["1", "2"])
        #expect(ids(row(model, "\(key).\(TagFixture.nexus)")?.state) == ["3"])
        if case let .byFilter(entries, _) = row(model, "\(key).\(TagFixture.nexus)")?.state { #expect(entries.first?.inLibrary == true) }
        #expect(row(model, "\(key).\(TagFixture.emperor)")?.state == .noResults)
        // Olympus was asked with its dropdown (position 1, «Magia» = 17), as a SEARCH without text
        let sent = server.variables("FetchSourceMangaByTag").first { $0["source"] as? String == TagFixture.olympus }
        #expect(sent?["type"] as? String == "SEARCH")
        let filters = sent?["filters"] as? [[String: Int]]
        #expect(filters == [["position": 1, "selectState": 17]])
    }

    @Test func aSourceWithoutFilterShowsWhatTheServerKnowsAndTheMessageIfThereIsNothing() async throws {
        defer { RecsFixture.clearServer(key) }
        try respondStandard()
        let model = model()
        model.start()
        await settle(model)
        // the fake «known» answer is the same for every source: «Magia» (10, 12) but not «Magia negra» (11)
        if case let .known(entries, _) = row(model, "\(key).\(TagFixture.insanos)")?.state {
            #expect(entries.map(\.key) == ["10", "12"])
        } else {
            Issue.record("InsanosScan: \(String(describing: row(model, "\(key).\(TagFixture.insanos)")?.state))")
        }
        // none known and no genre filter: it can't be searched by tag
        server.respond("SuwaTagKnown", .success(TagApiFixture.known([])))
        let again = self.model()
        again.start()
        await settle(again)
        #expect(row(again, "\(key).\(TagFixture.inmortal)")?.state == .unsupported)
    }

    @Test func aSourceThatFiltersButHasNotTheTagAndKnowsNoneSaysItHasNotThatTag() async throws {
        defer { RecsFixture.clearServer(key) }
        try respondStandard()
        server.respond("SuwaTagKnown", .success(TagApiFixture.known([])))
        let model = model(tag: "Puto-Amo")
        model.start()
        await settle(model)
        #expect(row(model, "\(key).\(TagFixture.olympus)")?.state == .noTag)
        #expect(row(model, "\(key).\(TagFixture.insanos)")?.state == .unsupported)
        #expect(server.count("FetchSourceMangaByTag") == 0)
    }

    // MARK: D10

    @Test func aTagNoSourceUsesHasNothingFound() async throws {
        defer { RecsFixture.clearServer(key) }
        try respondStandard()
        server.respond("SuwaTagKnown", .success(TagApiFixture.known([])))
        let model = model(tag: "Torres")
        model.start()
        await settle(model)
        #expect(model.nothingFound)
        let found = self.model()
        found.start()
        await settle(found)
        #expect(!found.nothingFound)
    }

    // MARK: H7

    @Test func withTheServerDownItDoesNotSayThereIsNothingMore() async throws {
        defer { RecsFixture.clearServer(key) }
        server.respond("SuwaTagFilters", .failure(URLError(.notConnectedToInternet)))
        let model = model()
        model.start()
        await settle(model)
        #expect(model.rows.dropFirst().allSatisfy { $0.state == .failed })
        #expect(!model.nothingFound)
        // a row that did answer and found nothing, with none failing, does say it
        try respondStandard()
        server.respond("SuwaTagKnown", .success(TagApiFixture.known([])))
        let quiet = self.model(tag: "Torres")
        quiet.start()
        await settle(quiet)
        #expect(quiet.nothingFound)
    }

    // MARK: D8, R11 · failures

    @Test func aSourceThatFailsIsNoRespondioAndDoesNotStopTheOthers() async throws {
        defer { RecsFixture.clearServer(key) }
        try respondStandard()
        server.respond("FetchSourceMangaByTag", source: TagFixture.nexus, .failure(URLError(.timedOut)))
        let model = model()
        model.start()
        await settle(model)
        #expect(row(model, "\(key).\(TagFixture.nexus)")?.state == .failed)
        #expect(ids(row(model, "\(key).\(TagFixture.olympus)")?.state) == ["1", "2"])
    }

    @Test func ifTheFiltersCantBeReadTheServerRowsSayNoRespondio() async throws {
        defer { RecsFixture.clearServer(key) }
        try respondStandard()
        server.respond("SuwaTagFilters", .failure(URLError(.notConnectedToInternet)))
        let model = model(library: [libraryManga(1, "Hechizos", tags: ["Magia"])])
        model.start()
        await settle(model)
        for source in sources {
            #expect(row(model, source.key)?.state == .failed, "\(source.name)")
        }
        // the library is local: it still answers
        #expect(ids(row(model, TagSearchModel.libraryRowId)?.state) == ["1"])
    }

    // MARK: R11 · library

    @Test func theLibraryRowComesFromTheLibraryByCanonicalGenreWithoutTheNetwork() async throws {
        defer { RecsFixture.clearServer(key) }
        try respondStandard()
        let library = [
            libraryManga(1, "Hechizos", tags: ["Magia", "Acción"]),
            libraryManga(2, "Oscuro", tags: ["Magia negra"]),
            libraryManga(3, "Otro idioma", tags: ["magic"], source: TagFixture.insanos),
            libraryManga(4, "Sin etiquetas", tags: [])
        ]
        let model = model(tag: "Magia", library: library)
        model.start()
        await settle(model)
        let state = row(model, TagSearchModel.libraryRowId)?.state
        #expect(ids(state) == ["1", "3"])
        if case let .library(entries, _) = state { #expect(entries.allSatisfy { $0.inLibrary }) }
        let empty = self.model(tag: "Torres", library: library)
        empty.start()
        await settle(empty)
        #expect(row(empty, TagSearchModel.libraryRowId)?.state == .noResults)
    }

    // MARK: R12

    @Test func theDiscardsOfSuwa45DoNotHideAnythingHere() async throws {
        defer { RecsFixture.clearServer(key) }
        try respondStandard()
        RecsFixture.setServer(key)
        let store = SuwayomiDiscardStore(parentKey: key, transport: server.transport)
        server.respond("SuwaDiscardInfo", .success(DiscardFixture.infoAnswer(title: "Manga 1", source: TagFixture.olympus)))
        server.respond("SuwaDiscardSet", .success(DiscardFixture.setAnswer(key: "suwa.recs.no.v1.1")))
        await store.discard(mangaId: 1, title: "Manga 1", serverSourceId: TagFixture.olympus)
        #expect(store.count == 1)
        let model = model()
        model.start()
        await settle(model)
        #expect(ids(row(model, "\(key).\(TagFixture.olympus)")?.state) == ["1", "2"])
    }

    // MARK: R6 · loading while waiting

    @Test func aRowIsLoadingUntilItsSearchEnds() async throws {
        defer { RecsFixture.clearServer(key) }
        try respondStandard()
        server.respond("FetchSourceMangaByTag", source: TagFixture.olympus, delay: 0.5, .success(TagApiFixture.page([1], source: TagFixture.olympus)))
        let model = model()
        model.start()
        try await eventually("Olympus is asked") { server.count("FetchSourceMangaByTag") >= 1 }
        #expect(row(model, "\(key).\(TagFixture.olympus)")?.state == .loading)
        await settle(model)
        #expect(ids(row(model, "\(key).\(TagFixture.olympus)")?.state) == ["1"])
    }

    @Test func fiveSlowSourcesAllEndWithinTheirOwnDeadlines() async throws {
        defer { RecsFixture.clearServer(key) }
        try respondStandard()
        for id in [TagFixture.olympus, TagFixture.nexus, TagFixture.emperor] {
            server.respond("FetchSourceMangaByTag", source: id, delay: 3, .success(TagApiFixture.page([1], source: id)))
        }
        server.respond("SuwaTagKnown", delay: 3, .success(TagApiFixture.known([])))
        let model = model(deadline: 0.3)
        let start = Date()
        model.start()
        await settle(model, timeout: 6)
        #expect(Date().timeIntervalSince(start) < 2.5)
        #expect(model.rows.dropFirst().allSatisfy { $0.state == .failed })
    }

    // MARK: R7 · lifecycle

    @Test func openingAMangaPageAndComingBackDoesNotCancelNorRestartTheSearch() async throws {
        defer { RecsFixture.clearServer(key) }
        try respondStandard()
        server.respond("FetchSourceMangaByTag", source: TagFixture.olympus, delay: 0.4, .success(TagApiFixture.page([1, 2], source: TagFixture.olympus)))
        let model = model()
        model.start()
        try await eventually("the search is on its way") { server.count("FetchSourceMangaByTag") >= 1 }
        // the screen is covered by a manga page (onDisappear) and shown again (onAppear): the view calls start() again
        model.start()
        await settle(model)
        #expect(ids(row(model, "\(key).\(TagFixture.olympus)")?.state) == ["1", "2"])
        #expect(server.count("FetchSourceMangaByTag") == 3)
        #expect(server.count("SuwaTagFilters") == 1)
        #expect(!model.rows.contains { $0.state == .failed })
    }

    @Test func closingTheScreenCancelsWhatIsPending() async throws {
        defer { RecsFixture.clearServer(key) }
        try respondStandard()
        let cancelled = Flag()
        let started = Flag()
        let slow: SuwayomiHelper.Transport = { [server] request in
            if SuwayomiFakeServer.operation(of: request) == "FetchSourceMangaByTag" {
                started.set()
                do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch {
                    cancelled.set()
                    throw error
                }
            }
            return try await server.transport(request)
        }
        var model: TagSearchModel? = self.model(transport: slow)
        model?.start()
        try await eventually("a source is being searched") { started.isSet }
        #expect(!cancelled.isSet)
        model = nil // the screen is gone
        try await eventually("the search was cancelled", timeout: .seconds(3)) { cancelled.isSet }
    }

    @Test func closingTheScreenWhileTheFiltersAreBeingReadCancelsThem() async throws {
        defer { RecsFixture.clearServer(key) }
        try respondStandard()
        let cancelled = Flag()
        let started = Flag()
        let slow: SuwayomiHelper.Transport = { [server] request in
            if SuwayomiFakeServer.operation(of: request) == "SuwaTagFilters" {
                started.set()
                do { try await Task.sleep(nanoseconds: 20_000_000_000) } catch {
                    cancelled.set()
                    throw error
                }
            }
            return try await server.transport(request)
        }
        var model: TagSearchModel? = self.model(transport: slow)
        model?.start()
        try await eventually("the filters are being read") { started.isSet }
        model = nil
        try await eventually("the read of the filters was cancelled at once, not at its 10 s deadline", timeout: .seconds(3)) { cancelled.isSet }
    }

    @Test func aCancellationIsNeverPaintedAsNoRespondio() async throws {
        defer { RecsFixture.clearServer(key) }
        try respondStandard()
        let cancelled = Flag()
        let started = Flag()
        let slow: SuwayomiHelper.Transport = { [server] request in
            if SuwayomiFakeServer.operation(of: request) == "FetchSourceMangaByTag" {
                started.set()
                do { try await Task.sleep(nanoseconds: 20_000_000_000) } catch {
                    cancelled.set()
                    throw error
                }
            }
            return try await server.transport(request)
        }
        let model = model(transport: slow)
        model.start()
        try await eventually("a source is being searched") { started.isSet }
        model.cancel()
        try await eventually("the search was cancelled", timeout: .seconds(3)) { cancelled.isSet }
        // the positive signal is in: now nothing may have been painted as a failure
        #expect(!model.rows.contains { $0.state == .failed })
    }

    // MARK: R3 · full equality

    @Test func twoRowsWithTheSameIdButDifferentStateAreNotEqual() {
        let loading = TagSearchRow(id: "a", title: "A", source: nil, state: .loading)
        var done = loading
        done.state = .noResults
        #expect(loading != done)
        #expect(loading == TagSearchRow(id: "a", title: "A", source: nil, state: .loading))
    }

    // MARK: R11 · who gets a button

    @Test func theTagIsAButtonOnlyForAServerSourceAndNotEmpty() {
        let config = SuwayomiServerSourceConfig(
            key: "\(key).\(TagFixture.olympus)", parentKey: key, serverSourceId: TagFixture.olympus, name: "Olympus", lang: "es",
            iconUrl: "", isNsfw: false, supportsLatest: true, available: true
        )
        let child: (String) -> SuwayomiServerSourceConfig? = { $0 == config.key ? config : nil }
        #expect(SuwayomiTagButton.isButton(tag: "Magia", sourceKey: config.key, child: child))
        #expect(!SuwayomiTagButton.isButton(tag: "Magia", sourceKey: "multi.mangadex", child: child))
        #expect(!SuwayomiTagButton.isButton(tag: "", sourceKey: config.key, child: child))
        #expect(!SuwayomiTagButton.isButton(tag: "  ", sourceKey: config.key, child: child))
    }

    // MARK: R10 · the sources

    @Test func theSearchSourcesAreTheActiveLanguagesPlusTheOnesInTheLibraryAndOnlyTheServersForTags() {
        func make(_ key: String, _ languages: [String]) -> AidokuRunner.Source {
            .init(url: nil, key: key, name: key, version: 1, languages: languages, contentRating: .safe, runner: TestableSourceRunner())
        }
        let all = [make("srv.1", ["es"]), make("srv.2", ["ja"]), make("srv.3", ["ja"]), make("local.1", ["es"]), make("any", ["multi"])]
        let visible = SearchSources.visible(all, active: ["es"], inLibrary: ["srv.3"])
        #expect(visible.map(\.key) == ["srv.1", "srv.3", "local.1", "any"])
        let config: (String) -> SuwayomiServerSourceConfig? = { key in
            key.hasPrefix("srv.") ? .init(key: key, parentKey: "srv", serverSourceId: "1", name: key, lang: "es", iconUrl: "", isNsfw: false, supportsLatest: true, available: true) : nil
        }
        #expect(SearchSources.serverSources(visible, child: config).map(\.key) == ["srv.1", "srv.3"])
    }

    @Test func theTextsOfTheScreen() {
        let expected = [
            "TAG_SEARCH_LIBRARY": "En tu biblioteca",
            "TAG_SEARCH_KNOWN": "Solo los que el servidor ya conoce",
            "TAG_SEARCH_UNSUPPORTED": "Esta fuente no deja buscar por etiqueta",
            "TAG_SEARCH_NO_TAG": "No tiene esta etiqueta",
            "TAG_SEARCH_NOTHING": "No hay más mangas con esta etiqueta en tus fuentes"
        ]
        for (key, text) in expected {
            #expect(spanishText(key) == text, "\(key)")
            #expect(englishText(key) != nil, "\(key)")
        }
    }
}
