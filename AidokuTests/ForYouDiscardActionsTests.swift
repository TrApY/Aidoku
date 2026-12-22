//
//  ForYouDiscardActionsTests.swift
//  AidokuTests
//
//  SUWA-45 point 3: «No me interesa» in «Para ti» (D17, D20, D22, R15, R16): the card goes at once, the notice
//  «Descartado · Deshacer» lasts 5 s, a failed save gives the card back, and the texts.
//

import AidokuRunner
import Foundation
import Testing

@testable import Aidoku

@MainActor
@Suite(.serialized) struct ForYouDiscardActionsTests {
    let key = "suwayomi.recs-r3"
    let server = SuwayomiFakeServer()

    private func respond() {
        let ids = [1645, 291, 500]
        server.respond("SuwaRecsForYou", .success(RecsFixture.forYouAnswer(
            recs: RecsFixture.list(at: "2026-12-21T01:11:32+01:00", ids.prefix(2).map { ($0, RecsFixture.olympus, "r") }),
            reserva: RecsFixture.list(at: "2026-12-21T01:11:32+01:00", [(500, RecsFixture.olympus, "r")]),
            estado: RecsFixture.status(ok: true),
            discards: []
        )))
        server.respond("SuwaRecsMangas", .success(RecsFixture.mangasAnswer(ids.map { .init($0, "Manga \($0)", RecsFixture.olympus, false) })))
        server.respond("SuwaDiscardInfo", .success(DiscardFixture.infoAnswer(title: "Manga 1645", source: RecsFixture.olympus)))
        server.respond("SuwaDiscardSet", .success(DiscardFixture.setAnswer(key: "suwa.recs.no.v1.1645")))
        server.respond("SuwaDiscardDelete", .success(DiscardFixture.deleteAnswer()))
        server.respond("SuwaDiscardCheck", .success(DiscardFixture.checkAnswer(stored: false)))
        server.respond("SuwaDiscardLibrary", .success(DiscardFixture.libraryAnswer([])))
    }

    private func model(duration: TimeInterval = 5) -> (ForYouViewModel, SuwayomiDiscardStore) {
        RecsFixture.setServer(key)
        let store = SuwayomiDiscardStore(parentKey: key, transport: server.transport)
        let viewModel = ForYouViewModel(
            connection: { [key] in key }, cache: SuwayomiRecsCache(directory: nil), transport: server.transport,
            noticeDuration: duration, storeFor: { _ in store }
        )
        return (viewModel, store)
    }

    private func ids(_ viewModel: ForYouViewModel) -> [Int] {
        if case let .loaded(_, entries) = viewModel.state { return entries.map(\.mangaId) }
        return []
    }

    private func firstEntry(_ viewModel: ForYouViewModel) throws -> SuwayomiRecs.Entry {
        guard case let .loaded(_, entries) = viewModel.state, let entry = entries.first else {
            throw CancellationError()
        }
        return entry
    }

    @Test func discardingRemovesTheCardAtOnceBringsTheNextAndShowsTheNotice() async throws {
        defer { RecsFixture.clearServer(key) }
        respond()
        let (viewModel, _) = model()
        await viewModel.refreshIfNeeded()
        #expect(ids(viewModel) == [1645, 291, 500])
        let entry = try firstEntry(viewModel)
        let task = Task { await viewModel.discard(entry) }
        await Task.yield()
        // before the server answers: card gone, notice up
        #expect(ids(viewModel) == [291, 500])
        #expect(viewModel.notice == .discarded(mangaId: 1645, title: "Manga 1645"))
        await task.value
        #expect(ids(viewModel) == [291, 500])
        #expect(viewModel.notice == .discarded(mangaId: 1645, title: "Manga 1645"))
        #expect(server.count("SuwaDiscardSet") == 1)
    }

    @Test func aFailedSaveGivesTheCardBackAndSaysSo() async throws {
        defer { RecsFixture.clearServer(key) }
        respond()
        server.respond("SuwaDiscardSet", .failure(URLError(.notConnectedToInternet)))
        server.respond("SuwaDiscardCheck", .failure(URLError(.notConnectedToInternet)))
        let (viewModel, _) = model()
        await viewModel.refreshIfNeeded()
        await viewModel.discard(try firstEntry(viewModel))
        #expect(ids(viewModel) == [1645, 291, 500])
        #expect(viewModel.notice == .saveFailed)
    }

    @Test func undoInsideTheWindowPutsTheCardBackInItsPlace() async throws {
        defer { RecsFixture.clearServer(key) }
        respond()
        let (viewModel, _) = model()
        await viewModel.refreshIfNeeded()
        await viewModel.discard(try firstEntry(viewModel))
        await viewModel.undo()
        #expect(ids(viewModel) == [1645, 291, 500])
        #expect(viewModel.notice == nil)
        #expect(server.count("SuwaDiscardDelete") == 1)
    }

    @Test func aFailedUndoSaysSoAndTheCardStaysDiscarded() async throws {
        defer { RecsFixture.clearServer(key) }
        respond()
        let (viewModel, _) = model()
        await viewModel.refreshIfNeeded()
        await viewModel.discard(try firstEntry(viewModel))
        server.respond("SuwaDiscardDelete", .failure(URLError(.notConnectedToInternet)))
        server.respond("SuwaDiscardCheck", .success(DiscardFixture.checkAnswer(stored: true)))
        await viewModel.undo()
        #expect(ids(viewModel) == [291, 500])
        #expect(viewModel.notice == .saveFailed)
    }

    private func model(sleeper: ManualSleeper) -> (ForYouViewModel, SuwayomiDiscardStore) {
        RecsFixture.setServer(key)
        let store = SuwayomiDiscardStore(parentKey: key, transport: server.transport)
        let viewModel = ForYouViewModel(
            connection: { [key] in key }, cache: SuwayomiRecsCache(directory: nil), transport: server.transport,
            sleep: sleeper.sleep, storeFor: { _ in store }
        )
        return (viewModel, store)
    }

    /// A10: the 5 s are the duration asked of the clock (nothing is waited for), and the notice goes when it ends.
    @Test func theNoticeLastsFiveSecondsAndGoesAwayWhenTheClockSaysSo() async throws {
        defer { RecsFixture.clearServer(key) }
        respond()
        let sleeper = ManualSleeper()
        let (viewModel, _) = model(sleeper: sleeper)
        await viewModel.refreshIfNeeded()
        await viewModel.discard(try firstEntry(viewModel))
        try await eventually("the notice asked the clock for its time") { sleeper.requested == [5] }
        #expect(viewModel.notice != nil)
        sleeper.release()
        try await eventually("the notice went away") { viewModel.notice == nil }
        // and undo after it is no longer offered: nothing is sent
        await viewModel.undo()
        #expect(server.count("SuwaDiscardDelete") == 0)
        #expect(ids(viewModel) == [291, 500])
    }

    @Test func aNewNoticeRestartsTheTimeAndTheOldOneCannotClearIt() async throws {
        defer { RecsFixture.clearServer(key) }
        respond()
        server.respond("SuwaDiscardInfo", .success(DiscardFixture.infoAnswer(title: "Manga", source: RecsFixture.olympus)))
        let sleeper = ManualSleeper()
        let (viewModel, _) = model(sleeper: sleeper)
        await viewModel.refreshIfNeeded()
        await viewModel.discard(try firstEntry(viewModel))
        await viewModel.discard(try firstEntry(viewModel))
        try await eventually("two timers were asked for") { sleeper.requested == [5, 5] }
        #expect(viewModel.notice != nil)
        sleeper.release()
        try await eventually("the notice went away") { viewModel.notice == nil }
    }

    // MARK: A4 · H4, H5

    /// A transport where the write of each manga takes `delays[id]` and fails if `failing` has it.
    private func scripted(delays: [Int: TimeInterval] = [:], failing: Set<Int> = [], reached: EventCounter = EventCounter()) -> SuwayomiHelper.Transport {
        { [server] request in
            let operation = SuwayomiFakeServer.operation(of: request)
            let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            let variables = body["variables"] as? [String: Any] ?? [:]
            let id = (variables["key"] as? String).flatMap { SuwayomiDiscardCodec.mangaId(ofKey: $0) } ?? (variables["id"] as? Int) ?? 0
            if operation == "SuwaDiscardSet" { reached.increment() }
            if operation == "SuwaDiscardSet" || operation == "SuwaDiscardInfo" || operation == "SuwaDiscardDelete" {
                try await Task.sleep(nanoseconds: UInt64((delays[id] ?? 0) * 1_000_000_000))
                if operation == "SuwaDiscardSet", failing.contains(id) { throw URLError(.notConnectedToInternet) }
            }
            if operation == "SuwaDiscardSet" {
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (DiscardFixture.setAnswer(key: SuwayomiDiscardCodec.key(id)), response)
            }
            return try await server.transport(request)
        }
    }

    private func scriptedModel(
        _ transport: @escaping SuwayomiHelper.Transport,
        sleeper: ManualSleeper? = nil
    ) -> (ForYouViewModel, SuwayomiDiscardStore) {
        RecsFixture.setServer(key)
        let store = SuwayomiDiscardStore(parentKey: key, transport: transport)
        let viewModel = ForYouViewModel(
            connection: { [key] in key }, cache: SuwayomiRecsCache(directory: nil), transport: server.transport,
            sleep: sleeper?.sleep ?? NoticeTimer.real, storeFor: { _ in store }
        )
        return (viewModel, store)
    }

    private func entry(_ viewModel: ForYouViewModel, _ id: Int) throws -> SuwayomiRecs.Entry {
        guard case let .loaded(_, entries) = viewModel.state, let found = entries.first(where: { $0.mangaId == id }) else { throw CancellationError() }
        return found
    }

    @Test func aFailureOfAnEarlierMangaDoesNotReplaceTheNoticeOfTheLaterOne() async throws {
        defer { RecsFixture.clearServer(key) }
        respond()
        server.respond("SuwaDiscardInfo", .success(DiscardFixture.infoAnswer(title: "Manga", source: RecsFixture.olympus)))
        let reached = EventCounter()
        let (viewModel, _) = scriptedModel(scripted(delays: [1645: 0.4], failing: [1645], reached: reached))
        await viewModel.refreshIfNeeded()
        let first = try entry(viewModel, 1645)
        let second = try entry(viewModel, 291)
        let discardingFirst = Task { await viewModel.discard(first) }
        try await eventually("the first write is on its way") { reached.count == 1 }
        await viewModel.discard(second)
        #expect(viewModel.notice == .discarded(mangaId: 291, title: "Manga 291"))
        await discardingFirst.value
        // the first one failed (its card is back) but the notice of the second, with its «Deshacer», stays
        #expect(viewModel.notice == .discarded(mangaId: 291, title: "Manga 291"))
        #expect(ids(viewModel) == [1645, 500])
    }

    /// B1: the notice is gone after its 5 s and the write fails later (the server takes up to 20 s to give up):
    /// the card comes back and it is told, as long as the user did nothing else meanwhile.
    @Test func aFailureAfterTheNoticeExpiredIsStillTold() async throws {
        defer { RecsFixture.clearServer(key) }
        respond()
        server.respond("SuwaDiscardInfo", .success(DiscardFixture.infoAnswer(title: "Manga", source: RecsFixture.olympus)))
        server.respond("SuwaDiscardCheck", .success(DiscardFixture.checkAnswer(stored: false)))
        let sleeper = ManualSleeper()
        let reached = EventCounter()
        let (viewModel, _) = scriptedModel(scripted(delays: [1645: 0.6], failing: [1645], reached: reached), sleeper: sleeper)
        await viewModel.refreshIfNeeded()
        let first = try entry(viewModel, 1645)
        let discarding = Task { await viewModel.discard(first) }
        try await eventually("the write is on its way") { reached.count == 1 }
        sleeper.release() // the 5 s of the notice are over
        try await eventually("the notice went away") { viewModel.notice == nil }
        await discarding.value
        #expect(viewModel.notice == .saveFailed)
        #expect(ids(viewModel) == [1645, 291, 500])
    }

    /// B1, the other side: if the user did something after (another discard), the late failure doesn't pile on.
    @Test func aLateFailureAfterAnotherActionStaysQuiet() async throws {
        defer { RecsFixture.clearServer(key) }
        respond()
        server.respond("SuwaDiscardInfo", .success(DiscardFixture.infoAnswer(title: "Manga", source: RecsFixture.olympus)))
        server.respond("SuwaDiscardCheck", .success(DiscardFixture.checkAnswer(stored: false)))
        let sleeper = ManualSleeper()
        let reached = EventCounter()
        let (viewModel, _) = scriptedModel(scripted(delays: [1645: 0.6], failing: [1645], reached: reached), sleeper: sleeper)
        await viewModel.refreshIfNeeded()
        let first = try entry(viewModel, 1645)
        let second = try entry(viewModel, 291)
        let discarding = Task { await viewModel.discard(first) }
        try await eventually("the write is on its way") { reached.count == 1 }
        await viewModel.discard(second)
        await discarding.value
        #expect(viewModel.notice == .discarded(mangaId: 291, title: "Manga 291"))
    }

    @Test func aFailureAfterUndoingItShowsNothing() async throws {
        defer { RecsFixture.clearServer(key) }
        respond()
        server.respond("SuwaDiscardInfo", .success(DiscardFixture.infoAnswer(title: "Manga", source: RecsFixture.olympus)))
        server.respond("SuwaDiscardCheck", .success(DiscardFixture.checkAnswer(stored: false)))
        let reached = EventCounter()
        let (viewModel, _) = scriptedModel(scripted(delays: [1645: 0.4], failing: [1645], reached: reached))
        await viewModel.refreshIfNeeded()
        let first = try entry(viewModel, 1645)
        let discarding = Task { await viewModel.discard(first) }
        try await eventually("the write is on its way") { reached.count == 1 }
        await viewModel.undo()
        await discarding.value
        #expect(viewModel.notice == nil)
        #expect(ids(viewModel) == [1645, 291, 500])
    }

    @Test func aFailedReadStaysAnErrorWhenTheDiscardsChange() async throws {
        defer { RecsFixture.clearServer(key) }
        server.respond("SuwaRecsForYou", .failure(URLError(.notConnectedToInternet)))
        server.respond("SuwaDiscardInfo", .success(DiscardFixture.infoAnswer(title: "Manga 7", source: RecsFixture.olympus)))
        server.respond("SuwaDiscardSet", .success(DiscardFixture.setAnswer(key: "suwa.recs.no.v1.7")))
        let (viewModel, store) = scriptedModel(server.transport)
        await viewModel.refreshIfNeeded()
        #expect(viewModel.state == .error)
        // a discard made from a manga page: «Reintentar» must not turn into an endless spinner
        await store.discard(mangaId: 7, title: "Manga 7", serverSourceId: RecsFixture.olympus)
        #expect(viewModel.state == .error)
        #expect(viewModel.discardedCount == 1)
        // and a good read afterwards does recover
        respond()
        await viewModel.load(force: true)
        #expect(ids(viewModel) == [1645, 291, 500])
    }

    @Test func theTextsOfThePointAreInSpanishAndEnglish() {
        let expected = [
            "FOR_YOU_NOT_INTERESTED": "No me interesa",
            "FOR_YOU_DISCARDED": "Descartado",
            "FOR_YOU_UNDO": "Deshacer",
            "FOR_YOU_SAVE_FAILED": "No se ha podido guardar",
            "FOR_YOU_SEARCHING_MORE": "Buscando más: vuelve en un rato"
        ]
        for (key, text) in expected {
            #expect(spanishText(key) == text, "\(key)")
        }
        for key in expected.keys {
            #expect(englishText(key) != nil, "\(key)")
        }
    }
}

func englishText(_ key: String) -> String? {
    guard let path = Bundle.main.path(forResource: "en", ofType: "lproj"), let bundle = Bundle(path: path) else { return nil }
    let text = bundle.localizedString(forKey: key, value: "·sin traducir·", table: nil)
    return text == "·sin traducir·" ? nil : text
}
