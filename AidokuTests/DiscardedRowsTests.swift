//
//  DiscardedRowsTests.swift
//  AidokuTests
//
//  SUWA-45 point 5: the rows of «Descartados (N)» (D19, R4, R15).
//

import Foundation
import Testing

@testable import Aidoku

@MainActor
@Suite(.serialized) struct DiscardedRowsTests {
    private func discard(_ id: Int, _ title: String?, at: String?) -> SuwayomiDiscard {
        .init(mangaId: id, at: at, title: title, sourceId: RecsFixture.olympus, url: nil)
    }

    private func rows(_ discards: [SuwayomiDiscard]) -> [DiscardedRow] {
        DiscardedRows.make(
            discards, untitled: "Manga %d", locale: Locale(identifier: "es_ES"), timeZone: TimeZone(identifier: "Europe/Madrid") ?? .current
        )
    }

    @Test func theLatestComesFirstWithItsTitleAndDate() {
        let result = rows([
            discard(1, "Antiguo", at: "2026-12-01T10:00:00+01:00"),
            discard(2, "Reciente", at: "2026-12-21T23:00:00+01:00")
        ])
        #expect(result.map(\.mangaId) == [2, 1])
        #expect(result.map(\.title) == ["Reciente", "Antiguo"])
        #expect(result.first?.date?.contains("21") == true)
        #expect(result.first?.date?.contains("2026") == true)
    }

    @Test func withoutATitleTheRowSaysMangaAndItsId() {
        let result = rows([discard(7, nil, at: nil), discard(8, "", at: "no es una fecha")])
        #expect(result.map(\.title).sorted() == ["Manga 7", "Manga 8"])
        #expect(result.allSatisfy { $0.date == nil })
    }

    @Test func theMenuTitleCarriesTheCount() {
        #expect(DiscardedRows.menuTitle(count: 3, format: spanishText("FOR_YOU_MENU_DISCARDED") ?? "") == "Descartados (3)")
        #expect(DiscardedRows.menuTitle(count: 0, format: spanishText("FOR_YOU_MENU_DISCARDED") ?? "") == "Descartados (0)")
    }

    @Test func theTextsOfTheScreen() {
        #expect(spanishText("FOR_YOU_ALLOW_AGAIN") == "Permitir que vuelva a salir")
        #expect(spanishText("FOR_YOU_DISCARDED_EMPTY") == "No has descartado nada")
        #expect(spanishText("FOR_YOU_DISCARDED_TITLE") == "Descartados")
        for key in ["FOR_YOU_ALLOW_AGAIN", "FOR_YOU_DISCARDED_EMPTY", "FOR_YOU_DISCARDED_TITLE", "FOR_YOU_MENU_DISCARDED", "FOR_YOU_DISCARDED_UNTITLED"] {
            #expect(englishText(key) != nil, "\(key)")
        }
    }
}

@MainActor
@Suite(.serialized) struct DiscardedMenuTests {
    let key = "suwayomi.recs-r5"
    let server = SuwayomiFakeServer()

    /// The count of the menu follows the store: what is being discarded counts, what is restored doesn't.
    @Test func theCountOfTheMenuFollowsTheStore() async throws {
        defer { RecsFixture.clearServer(key) }
        RecsFixture.setServer(key)
        server.respond("SuwaRecsForYou", .success(RecsFixture.forYouAnswer(
            recs: RecsFixture.list(at: "a", [(1, RecsFixture.olympus, "r")]), reserva: nil, estado: nil,
            discards: [("suwa.recs.no.v1.9", DiscardFixture.value(id: 9, title: "Otro", source: RecsFixture.olympus))]
        )))
        server.respond("SuwaRecsMangas", .success(RecsFixture.mangasAnswer([.init(1, "Manga 1", RecsFixture.olympus, false)])))
        server.respond("SuwaDiscardLibrary", .success(DiscardFixture.libraryAnswer([])))
        server.respond("SuwaDiscardDelete", .success(DiscardFixture.deleteAnswer()))
        let store = SuwayomiDiscardStore(parentKey: key, transport: server.transport)
        let viewModel = ForYouViewModel(
            connection: { [key] in key }, cache: SuwayomiRecsCache(directory: nil), transport: server.transport,
            storeFor: { _ in store }
        )
        await viewModel.refreshIfNeeded()
        #expect(viewModel.discardedCount == 1)
        #expect(viewModel.discardStore === store)
        await store.restore(mangaId: 9)
        #expect(viewModel.discardedCount == 0)
    }
}
