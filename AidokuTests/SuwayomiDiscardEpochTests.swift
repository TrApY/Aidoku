//
//  SuwayomiDiscardEpochTests.swift
//  AidokuTests
//
//  SUWA-45 R3 B4: a change of server (or the connection going away) invalidates what is in flight: a write or a
//  read that began before touches no state, no copy and no `lastRead`; a save asks and writes on the same server;
//  and «Para ti» forgets its list.
//

import Foundation
import Testing

@testable import Aidoku

@MainActor
@Suite(.serialized) struct SuwayomiDiscardEpochTests {
    let key = "suwayomi.recs-b4"
    let server = SuwayomiFakeServer()

    private func store(directory: URL? = nil, transport: SuwayomiHelper.Transport? = nil) -> SuwayomiDiscardStore {
        RecsFixture.setServer(key)
        return SuwayomiDiscardStore(
            parentKey: key, transport: transport ?? server.transport, cacheDirectory: directory, appLibrary: { _ in [] }
        )
    }

    private func respondSave(set delay: TimeInterval = 0) {
        server.respond("SuwaDiscardInfo", .success(DiscardFixture.infoAnswer(title: "Manga 5", source: RecsFixture.olympus)))
        server.respond("SuwaDiscardSet", delay: delay, .success(DiscardFixture.setAnswer(key: "suwa.recs.no.v1.5")))
        server.respond("SuwaDiscardCheck", .success(DiscardFixture.checkAnswer(stored: false)))
        server.respond("SuwaDiscardLibrary", .success(DiscardFixture.libraryAnswer([])))
    }

    private func copies(_ directory: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    }

    @Test func aWriteThatBeganBeforeTheResetTouchesNothing() async throws {
        defer { RecsFixture.clearServer(key) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("discards-b4-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        respondSave(set: 0.4)
        let store = store(directory: directory)
        let saving = Task { await store.discard(mangaId: 5, title: "Manga 5", serverSourceId: RecsFixture.olympus) }
        try await eventually("the write is on its way") { server.count("SuwaDiscardSet") == 1 }
        store.reset()
        _ = await saving.value
        #expect(store.discards.isEmpty)
        #expect(copies(directory).isEmpty)
    }

    @Test func aReadThatBeganBeforeTheResetAppliesNothingAndLeavesNoLastRead() async throws {
        defer { RecsFixture.clearServer(key) }
        server.respond(
            "SuwaDiscardList", delay: 0.4,
            .success(DiscardFixture.listAnswer([("suwa.recs.no.v1.7", DiscardFixture.value(id: 7, title: "Manga 7", source: RecsFixture.olympus))]))
        )
        server.respond("SuwaDiscardLibrary", .success(DiscardFixture.libraryAnswer([])))
        let store = store()
        let reading = Task { await store.refresh() }
        try await eventually("the read is on its way") { server.count("SuwaDiscardList") == 1 }
        store.reset()
        await reading.value
        #expect(store.discards.isEmpty)
        // without a `lastRead` the next one is not held back for 60 s
        server.respond("SuwaDiscardList", .success(DiscardFixture.listAnswer([])))
        await store.refresh()
        #expect(server.count("SuwaDiscardList") == 2)
    }

    @Test func aSaveWhoseServerChangedBetweenItsTwoRequestsDoesNotWrite() async {
        defer { RecsFixture.clearServer(key) }
        respondSave()
        let changing: SuwayomiHelper.Transport = { [server, key] request in
            let result = try await server.transport(request)
            if SuwayomiFakeServer.operation(of: request) == "SuwaDiscardInfo" {
                UserDefaults.standard.set("https://otro.example:4567", forKey: "\(key).server")
            }
            return result
        }
        let store = store(transport: changing)
        let saved = await store.discard(mangaId: 5, title: "Manga 5", serverSourceId: RecsFixture.olympus)
        #expect(server.count("SuwaDiscardInfo") == 1)
        #expect(server.count("SuwaDiscardSet") == 0)
        #expect(!saved)
    }

    @Test func removingTheConnectionEmptiesItsStore() async throws {
        defer { RecsFixture.clearServer(key) }
        respondSave()
        let store = store()
        SuwayomiDiscardStore.register(store, for: key)
        await store.discard(mangaId: 5, title: "Manga 5", serverSourceId: RecsFixture.olympus)
        #expect(store.count == 1)
        await SourceManager.shared.removeSuwayomiConnection(key)
        try await eventually("the store is empty") { store.discards.isEmpty }
    }

    @Test func aChangeOfConnectionIsAnnounced() async throws {
        let name = "\(key)-announce"
        let heard = Flag()
        let token = NotificationCenter.default.addObserver(forName: .suwayomiConnectionChanged, object: nil, queue: .main) { note in
            if note.object as? String == name { heard.set() }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        SuwayomiDiscardStore.connectionChanged(name)
        try await eventually("the change was announced") { heard.isSet }
    }

    // MARK: «Para ti» forgets

    private func respondList(_ ids: [Int], delay: TimeInterval = 0) {
        let items = ids.map { ($0, RecsFixture.olympus, "r\($0)") }
        server.respond("SuwaRecsForYou", delay: delay, .success(RecsFixture.forYouAnswer(
            recs: RecsFixture.list(at: "2026-12-21T01:11:32+01:00", items), reserva: nil, estado: RecsFixture.status(ok: true), discards: []
        )))
        server.respond("SuwaRecsMangas", .success(RecsFixture.mangasAnswer(ids.map { .init($0, "Manga \($0)", RecsFixture.olympus, false) })))
    }

    private func shownIds(_ viewModel: ForYouViewModel) -> [Int] {
        if case let .loaded(_, entries) = viewModel.state { return entries.map(\.mangaId) }
        return []
    }

    private func forYou(center: NotificationCenter) -> ForYouViewModel {
        RecsFixture.setServer(key)
        let store = SuwayomiDiscardStore(parentKey: key, transport: server.transport, appLibrary: { _ in [] })
        return ForYouViewModel(
            connection: { [key] in key }, cache: SuwayomiRecsCache(directory: nil), transport: server.transport,
            center: center, storeFor: { _ in store }
        )
    }

    @Test func forYouForgetsItsListAndItsLastReadWhenTheServerChanges() async throws {
        defer { RecsFixture.clearServer(key) }
        respondList([1, 2])
        let center = NotificationCenter()
        let viewModel = forYou(center: center)
        await viewModel.refreshIfNeeded()
        #expect(shownIds(viewModel) == [1, 2])
        // the new server doesn't answer: the old list must not stay on screen
        server.respond("SuwaRecsForYou", .failure(URLError(.notConnectedToInternet)))
        center.post(name: .suwayomiConnectionChanged, object: key)
        try await eventually("it read again at once and the old list is gone") { viewModel.state == .error }
        #expect(server.count("SuwaRecsForYou") == 2)
        // another connection's change is none of its business: it reads nothing; then the real one reads once
        respondList([3])
        center.post(name: .suwayomiConnectionChanged, object: "another")
        center.post(name: .suwayomiConnectionChanged, object: key)
        try await eventually("the new server's list is shown") { shownIds(viewModel) == [3] }
        #expect(server.count("SuwaRecsForYou") == 3)
    }

    @Test func aReadOfTheOldServerThatEndsAfterTheChangeIsNotShown() async throws {
        defer { RecsFixture.clearServer(key) }
        server.respond("SuwaRecsForYou", delay: 0.5, .success(RecsFixture.forYouAnswer(
            recs: RecsFixture.list(at: "2026-12-21T01:11:32+01:00", [(1, RecsFixture.olympus, "r")]),
            reserva: nil, estado: RecsFixture.status(ok: true), discards: []
        )), .success(RecsFixture.forYouAnswer(
            recs: RecsFixture.list(at: "2026-12-21T01:11:32+01:00", [(9, RecsFixture.olympus, "r")]),
            reserva: nil, estado: RecsFixture.status(ok: true), discards: []
        )))
        server.respond("SuwaRecsMangas", .success(RecsFixture.mangasAnswer([1, 9].map { .init($0, "Manga \($0)", RecsFixture.olympus, false) })))
        let center = NotificationCenter()
        let viewModel = forYou(center: center)
        let reading = Task { await viewModel.refreshIfNeeded() }
        try await eventually("the old read is on its way") { server.count("SuwaRecsForYou") == 1 }
        center.post(name: .suwayomiConnectionChanged, object: key)
        await reading.value
        try await eventually("the list of the new server is shown") { shownIds(viewModel) == [9] }
        #expect(server.count("SuwaRecsForYou") == 2)
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
