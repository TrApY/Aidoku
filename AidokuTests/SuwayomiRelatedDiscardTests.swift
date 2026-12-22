//
//  SuwayomiRelatedDiscardTests.swift
//  AidokuTests
//
//  SUWA-45 point 4 (D18, D23, D8): «Relacionados» keeps 15 and shows 10 without what is discarded, the manga page
//  offers «No me interesa» only for a server manga outside the library, and adding to the library drops the discard.
//

import AidokuRunner
import Foundation
import Testing

@testable import Aidoku

@MainActor
@Suite(.serialized) struct SuwayomiRelatedDiscardTests {
    let key = "suwayomi.recs-r4"
    let server = SuwayomiFakeServer()

    private var childKey: String { SuwayomiServerSourceConfig.key(parentKey: key, serverSourceId: RecsFixture.olympus) }

    private func child(_ sourceKey: String) -> SuwayomiServerSourceConfig? {
        guard sourceKey == childKey else { return nil }
        return .init(
            key: childKey, parentKey: key, serverSourceId: RecsFixture.olympus, name: "Olympus", lang: "es",
            iconUrl: "", isNsfw: false, supportsLatest: true, available: true
        )
    }

    private func entry(_ id: Int) -> SuwayomiRecs.Entry {
        .init(mangaId: id, sourceKey: childKey, title: "Manga \(id)", cover: nil, reason: "r", sourceName: "Olympus")
    }

    private func store(clock: @escaping () -> Date = Date.init) -> SuwayomiDiscardStore {
        RecsFixture.setServer(key)
        return SuwayomiDiscardStore(parentKey: key, transport: server.transport, now: clock)
    }

    private func respondOk() {
        server.respond("SuwaDiscardInfo", .success(DiscardFixture.infoAnswer(title: "Manga 5", source: RecsFixture.olympus)))
        server.respond("SuwaDiscardSet", .success(DiscardFixture.setAnswer(key: "suwa.recs.no.v1.5")))
        server.respond("SuwaDiscardDelete", .success(DiscardFixture.deleteAnswer()))
        server.respond("SuwaDiscardCheck", .success(DiscardFixture.checkAnswer(stored: false)))
        server.respond("SuwaDiscardLibrary", .success(DiscardFixture.libraryAnswer([])))
    }

    // MARK: D23 · 15 stored, 10 shown

    @Test func fifteenAreStoredAndTenShownWithoutWhatIsDiscarded() async {
        defer { RecsFixture.clearServer(key) }
        let ids = Array(100..<115)
        server.respond("SuwaRecsRelated", .success(RecsFixture.relatedAnswer(RecsFixture.list(ids.map { ($0, RecsFixture.olympus, "r") }))))
        server.respond("SuwaRecsMangas", .success(RecsFixture.mangasAnswer(ids.map { .init($0, "Manga \($0)", RecsFixture.olympus, false) })))
        RecsFixture.setServer(key)
        let cache = SuwayomiRecsCache(directory: nil)
        let entries = await SuwayomiRecs.loadRelated(
            sourceKey: childKey, mangaKey: "156", inLibrary: true, cache: cache, transport: server.transport, child: child
        )
        #expect(entries.count == 15)
        let hidden: Set<Int> = [100, 103]
        let shown = SuwayomiRecs.relatedVisible(entries, isHidden: { hidden.contains($0.mangaId) })
        #expect(shown.map(\.mangaId) == [101, 102, 104, 105, 106, 107, 108, 109, 110, 111])
        // R11: the copy is the list as the service wrote it
        let stored: [SuwayomiRecs.Entry]? = await cache.memory("\(key)|related|156")
        #expect(stored?.count == 15)
        #expect(SuwayomiRecs.relatedVisible(entries, isHidden: { _ in false }).count == 10)
    }

    // MARK: D18

    @Test func theButtonIsOnlyForAServerMangaOutsideTheLibrary() {
        let target = SuwayomiRecs.discardTarget(sourceKey: childKey, mangaKey: "291", inLibrary: false, child: child)
        #expect(target?.parentKey == key)
        #expect(target?.serverSourceId == RecsFixture.olympus)
        #expect(target?.mangaId == 291)
        #expect(SuwayomiRecs.discardTarget(sourceKey: childKey, mangaKey: "291", inLibrary: true, child: child) == nil)
        #expect(SuwayomiRecs.discardTarget(sourceKey: "multi.mangadex", mangaKey: "291", inLibrary: false, child: child) == nil)
        #expect(SuwayomiRecs.discardTarget(sourceKey: childKey, mangaKey: "abc", inLibrary: false, child: child) == nil)
    }

    @Test func theNoticeModelDiscardsUndoesAndSaysWhenItFails() async {
        defer { RecsFixture.clearServer(key) }
        respondOk()
        let store = store()
        let model = DiscardNoticeModel(duration: 5)
        await model.discard(store: store, mangaId: 5, title: "Manga 5", serverSourceId: RecsFixture.olympus)
        #expect(model.notice == .discarded(mangaId: 5, title: "Manga 5"))
        #expect(store.isDiscarded(mangaId: 5, title: "Manga 5", serverSourceId: RecsFixture.olympus))
        await model.undo(store: store)
        #expect(model.notice == nil)
        #expect(!store.isDiscarded(mangaId: 5, title: "Manga 5", serverSourceId: RecsFixture.olympus))
        server.respond("SuwaDiscardSet", .failure(URLError(.notConnectedToInternet)))
        server.respond("SuwaDiscardCheck", .failure(URLError(.notConnectedToInternet)))
        await model.discard(store: store, mangaId: 5, title: "Manga 5", serverSourceId: RecsFixture.olympus)
        #expect(model.notice == .saveFailed)
        #expect(!store.isDiscarded(mangaId: 5, title: "Manga 5", serverSourceId: RecsFixture.olympus))
    }

    @Test func theNoticeOfThePageLastsFiveSecondsAndGoesAwayWhenTheClockSaysSo() async throws {
        defer { RecsFixture.clearServer(key) }
        respondOk()
        let sleeper = ManualSleeper()
        let model = DiscardNoticeModel(sleep: sleeper.sleep)
        await model.discard(store: store(), mangaId: 5, title: "Manga 5", serverSourceId: RecsFixture.olympus)
        try await eventually("the notice asked the clock for its time") { sleeper.requested == [5] }
        #expect(model.notice != nil)
        sleeper.release()
        try await eventually("the notice went away") { model.notice == nil }
    }

    @Test func thePageReadsTheDiscardsOnceEvery60Seconds() async {
        defer { RecsFixture.clearServer(key) }
        respondOk()
        server.respond("SuwaDiscardList", .success(DiscardFixture.listAnswer([("suwa.recs.no.v1.5", DiscardFixture.value(id: 5, title: "Manga 5", source: RecsFixture.olympus))])))
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = store(clock: { now })
        await store.refresh()
        #expect(store.isDiscarded(mangaId: 5, title: "Manga 5", serverSourceId: RecsFixture.olympus))
        await store.refresh()
        #expect(server.count("SuwaDiscardList") == 1)
        // a failed read keeps what there is: with a discard already loaded, so keeping it means something (B5)
        now += 61
        server.respond("SuwaDiscardList", .failure(URLError(.timedOut)))
        await store.refresh()
        #expect(server.count("SuwaDiscardList") == 2)
        #expect(store.isDiscarded(mangaId: 5, title: "Manga 5", serverSourceId: RecsFixture.olympus))
        // and a read that does answer «none» takes it away
        now += 61
        server.respond("SuwaDiscardList", .success(DiscardFixture.listAnswer([])))
        await store.refresh()
        #expect(server.count("SuwaDiscardList") == 3)
        #expect(store.discards.isEmpty)
    }

    // MARK: D8

    @Test func addingToTheLibraryDropsTheDiscardOfAServerManga() async throws {
        defer { RecsFixture.clearServer(key) }
        respondOk()
        let store = store()
        await store.discard(mangaId: 5, title: "Manga 5", serverSourceId: RecsFixture.olympus)
        SuwayomiRecs.libraryAdded(sourceKey: childKey, mangaKey: "5", child: child, storeFor: { _ in store })
        #expect(store.discards.isEmpty)
        try await eventually("the delete reached the server") { server.count("SuwaDiscardDelete") == 1 }
    }

    @Test func addingAMangaOfAnotherSourceTouchesNothing() async {
        defer { RecsFixture.clearServer(key) }
        respondOk()
        let store = store()
        await store.discard(mangaId: 5, title: "Manga 5", serverSourceId: RecsFixture.olympus)
        SuwayomiRecs.libraryAdded(sourceKey: "multi.mangadex", mangaKey: "5", child: child, storeFor: { _ in store })
        #expect(store.count == 1)
    }

    // MARK: A4 · H9, H5

    @Test func theSectionStaysWhileThereIsANoticeEvenWithoutCards() {
        let card = entry(1)
        #expect(SuwayomiRecs.showsRelatedSection(visible: [card], notice: nil))
        #expect(!SuwayomiRecs.showsRelatedSection(visible: [], notice: nil))
        #expect(SuwayomiRecs.showsRelatedSection(visible: [], notice: .discarded(mangaId: 1, title: "Manga 1")))
        #expect(SuwayomiRecs.showsRelatedSection(visible: [], notice: .saveFailed))
    }

    @Test func aFailureAfterUndoingItShowsNothingOnThePage() async throws {
        defer { RecsFixture.clearServer(key) }
        respondOk()
        server.respond("SuwaDiscardSet", delay: 0.4, .failure(URLError(.notConnectedToInternet)))
        server.respond("SuwaDiscardCheck", .success(DiscardFixture.checkAnswer(stored: false)))
        let store = store()
        let model = DiscardNoticeModel(duration: 5)
        let discarding = Task { await model.discard(store: store, mangaId: 5, title: "Manga 5", serverSourceId: RecsFixture.olympus) }
        try await eventually("the write is on its way") { server.count("SuwaDiscardSet") == 1 }
        await model.undo(store: store)
        await discarding.value
        #expect(model.notice == nil)
    }

    /// B1 on the page: the notice expired and the write fails afterwards.
    @Test func aFailureAfterTheNoticeExpiredIsStillToldOnThePage() async throws {
        defer { RecsFixture.clearServer(key) }
        respondOk()
        server.respond("SuwaDiscardSet", delay: 0.6, .failure(URLError(.notConnectedToInternet)))
        let sleeper = ManualSleeper()
        let store = store()
        let model = DiscardNoticeModel(sleep: sleeper.sleep)
        let discarding = Task { await model.discard(store: store, mangaId: 5, title: "Manga 5", serverSourceId: RecsFixture.olympus) }
        try await eventually("the write is on its way") { server.count("SuwaDiscardSet") == 1 }
        sleeper.release()
        try await eventually("the notice went away") { model.notice == nil }
        await discarding.value
        #expect(model.notice == .saveFailed)
    }

    /// B3: «Volver a recomendar» is an action after the discard: it takes the notice away and the late failure
    /// of the first write says nothing.
    @Test func volverARecomendarTakesTheNoticeAwayAndSilencesTheEarlierFailure() async throws {
        defer { RecsFixture.clearServer(key) }
        respondOk()
        server.respond("SuwaDiscardSet", delay: 0.4, .failure(URLError(.notConnectedToInternet)))
        let store = store()
        let model = DiscardNoticeModel(duration: 5)
        let discarding = Task { await model.discard(store: store, mangaId: 5, title: "Manga 5", serverSourceId: RecsFixture.olympus) }
        try await eventually("the write is on its way") { server.count("SuwaDiscardSet") == 1 }
        #expect(model.notice == .discarded(mangaId: 5, title: "Manga 5"))
        await model.undo(store: store, mangaId: 5)
        #expect(model.notice == nil)
        await discarding.value
        #expect(model.notice == nil)
    }

    @Test func aFailedVolverARecomendarSaysSo() async throws {
        defer { RecsFixture.clearServer(key) }
        respondOk()
        await store().discard(mangaId: 5, title: "Manga 5", serverSourceId: RecsFixture.olympus)
        server.respond("SuwaDiscardDelete", .failure(URLError(.notConnectedToInternet)))
        server.respond("SuwaDiscardCheck", .success(DiscardFixture.checkAnswer(stored: true)))
        let store = store()
        await store.discard(mangaId: 5, title: "Manga 5", serverSourceId: RecsFixture.olympus)
        let model = DiscardNoticeModel(duration: 5)
        await model.undo(store: store, mangaId: 5)
        #expect(model.notice == .saveFailed)
    }

    /// D8 by behaviour (B5): adding the manga to the library through the real `MangaManager` takes its discard away
    /// (and the delete reaches the server), with no peeking at the code.
    @Test func addingAServerMangaThroughTheMangaManagerDropsItsDiscard() async throws {
        defer { RecsFixture.clearServer(key) }
        respondOk()
        let child = SuwayomiServerSourceConfig(
            key: "\(key).\(RecsFixture.olympus)", parentKey: key, serverSourceId: RecsFixture.olympus, name: "Olympus", lang: "es",
            iconUrl: "", isNsfw: false, supportsLatest: true, available: true
        )
        SuwayomiConnections.shared.register(child: child)
        defer { SuwayomiConnections.shared.unregister(child.key) }
        let store = store()
        SuwayomiDiscardStore.register(store, for: key)
        await store.discard(mangaId: 5, title: "Manga 5", serverSourceId: RecsFixture.olympus)
        #expect(store.count == 1)
        let manga = AidokuRunner.Manga(sourceKey: child.key, key: "5", title: "Manga 5")
        let chapter = AidokuRunner.Chapter(key: "c1", chapterNumber: 1)
        await MangaManager.shared.addToLibrary(manga: manga, chapters: [chapter], bindTrackers: false)
        try await eventually("the discard is gone and the delete reached the server") {
            store.discards.isEmpty && server.count("SuwaDiscardDelete") == 1
        }
        await MangaManager.shared.removeFromLibrary(mangaId: manga.identifier)
    }

    @Test func theTextsOfTheMangaPage() {
        #expect(spanishText("MANGA_DISCARD_UNDO") == "Volver a recomendar")
        #expect(spanishText("FOR_YOU_NOT_INTERESTED") == "No me interesa")
        #expect(englishText("MANGA_DISCARD_UNDO") != nil)
    }
}
