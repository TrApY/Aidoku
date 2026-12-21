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

    @Test func theNoticeGoesAwayAfterItsDuration() async throws {
        defer { RecsFixture.clearServer(key) }
        respond()
        let (viewModel, _) = model(duration: 0.2)
        await viewModel.refreshIfNeeded()
        await viewModel.discard(try firstEntry(viewModel))
        #expect(viewModel.notice != nil)
        try await Task.sleep(nanoseconds: 600_000_000)
        #expect(viewModel.notice == nil)
        // and undo after it is no longer offered: nothing is sent
        await viewModel.undo()
        #expect(server.count("SuwaDiscardDelete") == 0)
        #expect(ids(viewModel) == [291, 500])
    }

    @Test func theNoticeLastsFiveSecondsByDefault() async throws {
        defer { RecsFixture.clearServer(key) }
        respond()
        let (viewModel, _) = model()
        await viewModel.refreshIfNeeded()
        await viewModel.discard(try firstEntry(viewModel))
        try await Task.sleep(nanoseconds: 1_500_000_000)
        #expect(viewModel.notice != nil)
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
