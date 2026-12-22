//
//  SuwayomiDiscardLibraryRuleTests.swift
//  AidokuTests
//
//  SUWA-45 R2 (b), A2 and A7: a discard is only dropped when the manga is in the library of the server AND in the
//  one of the app, never one written after the read began, in batches of 200 with no cap; and a connection that
//  changes its address or user forgets the discards.
//

import Foundation
import Testing

@testable import Aidoku

@MainActor
@Suite(.serialized) struct SuwayomiDiscardLibraryRuleTests {
    let key = "suwayomi.recs-b1"
    let server = SuwayomiFakeServer()

    private func identifier(_ id: Int, source: String = RecsFixture.olympus) -> MangaIdentifier {
        .init(sourceKey: "\(key).\(source)", mangaKey: "\(id)")
    }

    private func discard(_ id: Int, source: String = RecsFixture.olympus) -> SuwayomiDiscard {
        .init(mangaId: id, at: nil, title: "Manga \(id)", sourceId: source, url: nil)
    }

    private func store(appLibrary: @escaping SuwayomiDiscardStore.AppLibrary, directory: URL? = nil) -> SuwayomiDiscardStore {
        RecsFixture.setServer(key)
        return SuwayomiDiscardStore(parentKey: key, transport: server.transport, cacheDirectory: directory, appLibrary: appLibrary)
    }

    private func respond(serverLibrary: [Int]) {
        server.respond("SuwaDiscardLibrary", .success(DiscardFixture.libraryAnswer(serverLibrary)))
        server.respond("SuwaDiscardDelete", .success(DiscardFixture.deleteAnswer()))
    }

    // MARK: A2

    @Test func inTheServerLibraryButNotInTheAppsIsKept() async {
        defer { RecsFixture.clearServer(key) }
        respond(serverLibrary: [7])
        let store = store(appLibrary: { _ in [] })
        await store.apply(serverDiscards: [discard(7)], readToken: store.beginRead())
        #expect(store.discards.keys.sorted() == [7])
        #expect(server.count("SuwaDiscardDelete") == 0)
    }

    @Test func inBothLibrariesItIsDropped() async {
        defer { RecsFixture.clearServer(key) }
        respond(serverLibrary: [7])
        let store = store(appLibrary: { ids in Set(ids) })
        await store.apply(serverDiscards: [discard(7), discard(8)], readToken: store.beginRead())
        #expect(store.discards.keys.sorted() == [8])
        #expect(server.count("SuwaDiscardDelete") == 1)
        #expect(server.variables("SuwaDiscardDelete").first?["key"] as? String == "suwa.recs.no.v1.7")
    }

    @Test func theAppLibraryIsAskedWithTheIdentifiersOfTheDiscardsSource() async {
        defer { RecsFixture.clearServer(key) }
        respond(serverLibrary: [7])
        let asked = AskedIds()
        let store = store(appLibrary: { ids in
            asked.add(ids)
            return Set(ids)
        })
        await store.apply(serverDiscards: [discard(7, source: RecsFixture.insanos)], readToken: store.beginRead())
        #expect(asked.all == [identifier(7, source: RecsFixture.insanos)])
    }

    @Test func untilTheAppLibraryLoadsNothingIsDropped() async {
        defer { RecsFixture.clearServer(key) }
        respond(serverLibrary: [7])
        let store = store(appLibrary: { _ in nil })
        await store.apply(serverDiscards: [discard(7)], readToken: store.beginRead())
        #expect(store.discards.keys.sorted() == [7])
        #expect(server.count("SuwaDiscardDelete") == 0)
    }

    @Test func aDiscardWrittenAfterTheReadBeganIsNeverDropped() async throws {
        defer { RecsFixture.clearServer(key) }
        respond(serverLibrary: [7])
        server.respond("SuwaDiscardInfo", .success(DiscardFixture.infoAnswer(title: "Manga 7", source: RecsFixture.olympus)))
        server.respond("SuwaDiscardSet", .success(DiscardFixture.setAnswer(key: "suwa.recs.no.v1.7")))
        let gate = Gate()
        let store = store(appLibrary: { ids in
            await gate.wait() // the app's answer arrives late
            return Set(ids)
        })
        let reading = Task { await store.apply(serverDiscards: [discard(7)], readToken: store.beginRead()) }
        try await eventually("the read is waiting for the app library") { await gate.isWaiting }
        // meanwhile the user discards it again
        await store.discard(mangaId: 7, title: "Manga 7", serverSourceId: RecsFixture.olympus)
        await gate.open()
        await reading.value
        #expect(store.discards.keys.sorted() == [7])
        #expect(server.count("SuwaDiscardDelete") == 0)
    }

    @Test func moreThanTwoHundredDiscardsAreAllCheckedInBatchesOf200() async {
        defer { RecsFixture.clearServer(key) }
        respond(serverLibrary: Array(1...450))
        let sizes = AskedIds()
        let store = store(appLibrary: { ids in
            sizes.add(ids)
            return Set(ids)
        })
        await store.apply(serverDiscards: (1...450).map { discard($0) }, readToken: store.beginRead())
        #expect(store.discards.isEmpty)
        #expect(server.count("SuwaDiscardDelete") == 450)
        #expect(server.count("SuwaDiscardLibrary") == 3)
        #expect(server.variables("SuwaDiscardLibrary").allSatisfy { ($0["ids"] as? [Int])?.count ?? 0 <= 200 })
        #expect(sizes.all.count == 450)
    }

    // MARK: A7

    private func defaults() -> UserDefaults {
        let name = "suwa45-b1-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name) ?? .standard
        defaults.removePersistentDomain(forName: name)
        // the connection as it was saved before (not through `save`, which would also announce a change)
        defaults.set("https://uno.example:4567", forKey: "\(key).server")
        defaults.set("a", forKey: "\(key).login.username")
        defaults.set("x", forKey: "\(key).login.password")
        return defaults
    }

    private func savedStore(directory: URL) async -> SuwayomiDiscardStore {
        server.respond("SuwaDiscardInfo", .success(DiscardFixture.infoAnswer(title: "Manga 5", source: RecsFixture.olympus)))
        server.respond("SuwaDiscardSet", .success(DiscardFixture.setAnswer(key: "suwa.recs.no.v1.5")))
        let store = store(appLibrary: { _ in [] }, directory: directory)
        SuwayomiDiscardStore.register(store, for: key)
        await store.discard(mangaId: 5, title: "Manga 5", serverSourceId: RecsFixture.olympus)
        return store
    }

    /// Changes the address of another connection with a store of its own and waits for it to be emptied: what
    /// was queued before has been handled by then.
    private func probe() async throws {
        let other = "\(key)-probe"
        let defaults = defaults()
        defaults.set("https://uno.example:4567", forKey: "\(other).server")
        server.respond("SuwaDiscardInfo", .success(DiscardFixture.infoAnswer(title: "Manga 5", source: RecsFixture.olympus)))
        server.respond("SuwaDiscardSet", .success(DiscardFixture.setAnswer(key: "suwa.recs.no.v1.5")))
        let store = SuwayomiDiscardStore(parentKey: other, transport: server.transport, appLibrary: { _ in [] })
        SuwayomiDiscardStore.register(store, for: other)
        await store.discard(mangaId: 5, title: "Manga 5", serverSourceId: RecsFixture.olympus)
        SuwayomiConnectionSettings.save(.init(server: "https://dos.example:4567", username: "", password: ""), key: other, defaults: defaults)
        try await eventually("the probe store is empty") { store.discards.isEmpty }
    }

    private func copies(_ directory: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    }

    @Test func changingTheAddressOrTheUserEmptiesTheStoreAndItsCopy() async throws {
        defer { RecsFixture.clearServer(key) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("discards-b1-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let defaults = defaults()
        let store = await savedStore(directory: directory)
        #expect(store.count == 1)
        #expect(copies(directory).count == 1)
        // the same values again: nothing is forgotten. A change of ANOTHER connection, queued after it, proves
        // the first one was already looked at.
        SuwayomiConnectionSettings.save(.init(server: "https://uno.example:4567", username: "a", password: "x"), key: key, defaults: defaults)
        try await probe()
        #expect(store.count == 1)
        // another address
        SuwayomiConnectionSettings.save(.init(server: "https://dos.example:4567", username: "a", password: "x"), key: key, defaults: defaults)
        try await eventually("the store is empty") { store.discards.isEmpty }
        #expect(copies(directory).isEmpty)
    }

    @Test func changingOnlyTheUserAlsoForgets() async throws {
        defer { RecsFixture.clearServer(key) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("discards-b2-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let defaults = defaults()
        let store = await savedStore(directory: directory)
        SuwayomiConnectionSettings.save(.init(server: "https://uno.example:4567", username: "b", password: "x"), key: key, defaults: defaults)
        try await eventually("the store is empty") { store.discards.isEmpty }
        #expect(copies(directory).isEmpty)
        // a changed password alone is the same user on the same server: it is kept
        let again = await savedStore(directory: directory)
        SuwayomiConnectionSettings.save(.init(server: "https://uno.example:4567", username: "b", password: "y"), key: key, defaults: defaults)
        try await probe()
        #expect(again.count == 1)
    }
}

private final class AskedIds: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [MangaIdentifier] = []
    var all: [MangaIdentifier] { lock.withLock { ids } }
    func add(_ new: [MangaIdentifier]) { lock.withLock { ids += new } }
}

private actor Gate {
    private var waiter: CheckedContinuation<Void, Never>?
    private var opened = false
    var isWaiting: Bool { waiter != nil }

    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func open() {
        opened = true
        waiter?.resume()
        waiter = nil
    }
}
