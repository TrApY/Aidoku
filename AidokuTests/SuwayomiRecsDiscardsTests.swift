//
//  SuwayomiRecsDiscardsTests.swift
//  AidokuTests
//
//  SUWA-45 «No me interesa», points 1 (R9-R14, D1, D24): writing, deleting and reading the discards
//  (`suwa.recs.no.v1.<mangaId>`) against the fake GraphQL server, and the store that owns them.
//

import AidokuRunner
import Foundation
import Testing

@testable import Aidoku

enum DiscardFixture {
    static let key291 = "suwa.recs.no.v1.291"

    static func setAnswer(key: String = key291, value: String = "{}") -> Data {
        Data(#"{"data":{"setGlobalMeta":{"meta":{"key":"\#(key)","value":\#(RecsFixture.quoted(value))}}}}"#.utf8)
    }

    static func deleteAnswer(meta: Bool = true) -> Data {
        let body = meta ? #"{"key":"\#(key291)","value":"{}"}"# : "null"
        return Data(#"{"data":{"deleteGlobalMeta":{"meta":\#(body)}}}"#.utf8)
    }

    static func infoAnswer(title: String = "Extiendo mi vida", url: String = "/series/extiendo", source: String = RecsFixture.insanos) -> Data {
        Data(#"{"data":{"manga":{"title":"\#(title)","url":"\#(url)","sourceId":"\#(source)"}}}"#.utf8)
    }

    /// `metas(filter:{key:{startsWith:…}})`: (key, value) pairs.
    static func listAnswer(_ metas: [(String, String)]) -> Data {
        let nodes = metas.map { #"{"key":"\#($0.0)","value":\#(RecsFixture.quoted($0.1))}"# }.joined(separator: ",")
        return Data(#"{"data":{"descartes":{"nodes":[\#(nodes)]}}}"#.utf8)
    }

    static func checkAnswer(stored: Bool) -> Data {
        let nodes = stored ? #"{"key":"\#(key291)","value":"{}"}"# : ""
        return Data(#"{"data":{"descartes":{"nodes":[\#(nodes)]}}}"#.utf8)
    }

    static func libraryAnswer(_ ids: [Int]) -> Data {
        let nodes = ids.map { #"{"id":\#($0)}"# }.joined(separator: ",")
        return Data(#"{"data":{"mangas":{"nodes":[\#(nodes)]}}}"#.utf8)
    }

    static func value(id: Int = 291, title: String = "Extiendo mi vida", source: String = RecsFixture.insanos, url: String = "/series/extiendo") -> String {
        SuwayomiDiscardCodec.encode(title: title, sourceId: source, url: url, at: "2026-12-21T23:00:00+01:00")
    }

    /// The GraphQL errors answer of a write that the server refused (HTTP 200).
    static let errors = Data(#"{"errors":[{"message":"boom"}],"data":null}"#.utf8)
}

// MARK: Key, value and the three server calls

@Suite(.serialized) struct SuwayomiRecsDiscardsTests {
    let key = "suwayomi.recs-d1"
    let server = SuwayomiFakeServer()

    private func discards(log: SuwayomiRequestLog? = nil, deadline: TimeInterval = 10) -> SuwayomiRecsDiscards {
        RecsFixture.setServer(key)
        let transport = log.map { $0.recording(server.transport) } ?? server.transport
        return SuwayomiRecsDiscards(parentKey: key, transport: transport, deadline: deadline)
    }

    private func decoded(_ text: String) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    @Test func theKeyIsThePrefixPlusTheMangaId() {
        #expect(SuwayomiDiscardCodec.prefix == "suwa.recs.no.v1.")
        #expect(SuwayomiDiscardCodec.key(291) == "suwa.recs.no.v1.291")
        #expect(SuwayomiDiscardCodec.mangaId(ofKey: "suwa.recs.no.v1.291") == 291)
        #expect(SuwayomiDiscardCodec.mangaId(ofKey: "suwa.recs.v1") == nil)
        #expect(SuwayomiDiscardCodec.mangaId(ofKey: "suwa.recs.no.v1.abc") == nil)
        #expect(SuwayomiDiscardCodec.mangaId(ofKey: "suwa.recs.no.v1.0") == nil)
    }

    @Test func theValueHasExactlyTheFieldsOfD1() throws {
        let value = SuwayomiDiscardCodec.encode(
            title: "Extiendo mi vida", sourceId: RecsFixture.insanos, url: "/series/extiendo", at: "2026-12-21T23:00:00+01:00"
        )
        let json = try decoded(value)
        #expect(Set(json.keys) == ["v", "at", "t", "s", "u"])
        #expect(json["v"] as? Int == 1)
        #expect(json["at"] as? String == "2026-12-21T23:00:00+01:00")
        #expect(json["t"] as? String == "Extiendo mi vida")
        #expect(json["s"] as? String == RecsFixture.insanos)
        #expect(json["u"] as? String == "/series/extiendo")
    }

    @Test func titleAndUrlAreCutAtTheirLimits() throws {
        let value = SuwayomiDiscardCodec.encode(
            title: String(repeating: "ñ", count: 300), sourceId: "1", url: "/" + String(repeating: "a", count: 1500), at: "x"
        )
        let json = try decoded(value)
        #expect((json["t"] as? String)?.count == 200)
        #expect((json["u"] as? String)?.count == 1000)
        #expect(value.utf8.count < 4096)
    }

    @Test func aValueIsDecodedAndABrokenOneStillCountsByItsKey() {
        let good = SuwayomiDiscardCodec.decode(key: DiscardFixture.key291, value: DiscardFixture.value())
        #expect(good == .init(mangaId: 291, at: "2026-12-21T23:00:00+01:00", title: "Extiendo mi vida", sourceId: RecsFixture.insanos, url: "/series/extiendo"))
        // R4: broken JSON or no `s`: only the id of the key
        let broken = SuwayomiDiscardCodec.decode(key: DiscardFixture.key291, value: #"{"v":1,"t":"x"#)
        #expect(broken == .init(mangaId: 291, at: nil, title: nil, sourceId: nil, url: nil))
        let noSource = SuwayomiDiscardCodec.decode(key: DiscardFixture.key291, value: #"{"v":1,"t":"Solo título"}"#)
        #expect(noSource?.sourceId == nil)
        #expect(noSource?.title == "Solo título")
        #expect(SuwayomiDiscardCodec.decode(key: "suwa.recs.v1", value: "{}") == nil)
    }

    // MARK: save (R9, R13)

    @Test func savingAsksTheServerForTitleUrlAndSourceThenSetsTheMeta() async throws {
        defer { RecsFixture.clearServer(key) }
        server.respond("SuwaDiscardInfo", .success(DiscardFixture.infoAnswer(url: "/series/extiendo")))
        server.respond("SuwaDiscardSet", .success(DiscardFixture.setAnswer()))
        let log = SuwayomiRequestLog()
        let saved = try await discards(log: log).save(mangaId: 291, now: Date(timeIntervalSince1970: 1_797_000_000))
        #expect(saved.mangaId == 291)
        #expect(saved.title == "Extiendo mi vida")
        #expect(server.variables("SuwaDiscardInfo").first?["id"] as? Int == 291)
        let sent = try #require(server.variables("SuwaDiscardSet").first)
        #expect(sent["key"] as? String == DiscardFixture.key291)
        // the url is the server's own, never the web address of the manga (R13)
        let json = try decoded(try #require(sent["value"] as? String))
        #expect(json["u"] as? String == "/series/extiendo")
        #expect(json["s"] as? String == RecsFixture.insanos)
        #expect(json["t"] as? String == "Extiendo mi vida")
        #expect(json["v"] as? Int == 1)
        let documents = RecsFixture.documents(log)
        #expect(documents.count == 2)
    }

    @Test func aWriteAnsweredWithHttp200AndErrorsIsNotSaved() async {
        defer { RecsFixture.clearServer(key) }
        server.respond("SuwaDiscardInfo", .success(DiscardFixture.infoAnswer()))
        server.respond("SuwaDiscardSet", .success(DiscardFixture.errors))
        await #expect(throws: (any Error).self) {
            _ = try await discards().save(mangaId: 291)
        }
    }

    @Test func aWriteAnsweredWithAnotherKeyIsNotSaved() async {
        defer { RecsFixture.clearServer(key) }
        server.respond("SuwaDiscardInfo", .success(DiscardFixture.infoAnswer()))
        server.respond("SuwaDiscardSet", .success(DiscardFixture.setAnswer(key: "suwa.recs.no.v1.999")))
        await #expect(throws: (any Error).self) {
            _ = try await discards().save(mangaId: 291)
        }
        server.respond("SuwaDiscardSet", .success(Data(#"{"data":{"setGlobalMeta":{"meta":null}}}"#.utf8)))
        await #expect(throws: (any Error).self) {
            _ = try await discards().save(mangaId: 291)
        }
    }

    @Test func aMangaTheServerDoesntHaveCantBeSaved() async {
        defer { RecsFixture.clearServer(key) }
        server.respond("SuwaDiscardInfo", .success(RecsFixture.graphQLError("manga")))
        await #expect(throws: (any Error).self) {
            _ = try await discards().save(mangaId: 291)
        }
        #expect(server.count("SuwaDiscardSet") == 0)
    }

    @Test func aSlowWriteStopsAtTheDeadline() async {
        defer { RecsFixture.clearServer(key) }
        server.respond("SuwaDiscardInfo", .success(DiscardFixture.infoAnswer()))
        server.respond("SuwaDiscardSet", delay: 8, .success(DiscardFixture.setAnswer()))
        let start = Date()
        await #expect(throws: (any Error).self) {
            _ = try await discards(deadline: 0.5).save(mangaId: 291)
        }
        #expect(Date().timeIntervalSince(start) < 4)
    }

    // MARK: delete (R9)

    @Test func deletingIsSuccessEvenIfTheMetaWasAlreadyGone() async throws {
        defer { RecsFixture.clearServer(key) }
        server.respond("SuwaDiscardDelete", .success(DiscardFixture.deleteAnswer(meta: false)))
        try await discards().delete(mangaId: 291)
        #expect(server.variables("SuwaDiscardDelete").first?["key"] as? String == DiscardFixture.key291)
        server.respond("SuwaDiscardDelete", .success(DiscardFixture.deleteAnswer(meta: true)))
        try await discards().delete(mangaId: 291)
    }

    @Test func deletingWithErrorsOrNoPayloadFails() async {
        defer { RecsFixture.clearServer(key) }
        server.respond("SuwaDiscardDelete", .success(DiscardFixture.errors))
        await #expect(throws: (any Error).self) { try await discards().delete(mangaId: 291) }
        server.respond("SuwaDiscardDelete", .success(Data(#"{"data":{"deleteGlobalMeta":null}}"#.utf8)))
        await #expect(throws: (any Error).self) { try await discards().delete(mangaId: 291) }
        server.respond("SuwaDiscardDelete", .failure(URLError(.notConnectedToInternet)))
        await #expect(throws: (any Error).self) { try await discards().delete(mangaId: 291) }
    }

    // MARK: read (R10)

    @Test func readingGivesTheDiscardsOfTheKeysWithThePrefix() async throws {
        defer { RecsFixture.clearServer(key) }
        server.respond("SuwaDiscardList", .success(DiscardFixture.listAnswer([
            (DiscardFixture.key291, DiscardFixture.value()),
            ("suwa.recs.no.v1.7", #"{"v":1"#),
            ("suwa.recs.no.v1.zzz", "{}")
        ])))
        let result = try await discards().read()
        #expect(result.map(\.mangaId) == [291, 7])
        #expect(result.last?.title == nil)
        #expect(server.variables("SuwaDiscardList").first?["prefix"] as? String == "suwa.recs.no.v1.")
    }

    @Test func anEmptyNodesListMeansNoDiscards() async throws {
        defer { RecsFixture.clearServer(key) }
        server.respond("SuwaDiscardList", .success(DiscardFixture.listAnswer([])))
        #expect(try await discards().read().isEmpty)
    }

    @Test func aMissingNullOrErroredAnswerIsAFailureNotNoDiscards() async {
        defer { RecsFixture.clearServer(key) }
        for answer in [
            DiscardFixture.errors,
            RecsFixture.graphQLError("metas"),
            Data(#"{"data":{}}"#.utf8),
            Data(#"{"data":{"descartes":null}}"#.utf8),
            Data(#"{"data":{"descartes":{"nodes":null}}}"#.utf8)
        ] {
            server.respond("SuwaDiscardList", .success(answer))
            await #expect(throws: (any Error).self) { _ = try await discards().read() }
        }
    }

    // MARK: D24 · only two mutations, only with the prefix

    @Test func theOnlyMutationsSentAreTheTwoOfD24WithThePrefix() async throws {
        defer { RecsFixture.clearServer(key) }
        server.respond("SuwaDiscardInfo", .success(DiscardFixture.infoAnswer()))
        server.respond("SuwaDiscardSet", .success(DiscardFixture.setAnswer()))
        server.respond("SuwaDiscardDelete", .success(DiscardFixture.deleteAnswer()))
        server.respond("SuwaDiscardList", .success(DiscardFixture.listAnswer([])))
        server.respond("SuwaDiscardCheck", .success(DiscardFixture.checkAnswer(stored: true)))
        server.respond("SuwaDiscardLibrary", .success(DiscardFixture.libraryAnswer([])))
        let log = SuwayomiRequestLog()
        let api = discards(log: log)
        _ = try await api.save(mangaId: 291)
        try await api.delete(mangaId: 291)
        _ = try await api.read()
        _ = try await api.isStored(mangaId: 291)
        _ = try await api.inLibrary(ids: [291])
        let mutations = RecsFixture.documents(log).filter { $0.hasPrefix("mutation ") }
        #expect(mutations.count == 2)
        #expect(mutations.contains { $0.contains("setGlobalMeta") })
        #expect(mutations.contains { $0.contains("deleteGlobalMeta") })
        #expect(mutations.allSatisfy { !$0.contains("deleteManga") && !$0.contains("updateManga") })
        let keys = (server.variables("SuwaDiscardSet") + server.variables("SuwaDiscardDelete")).compactMap { $0["key"] as? String }
        #expect(keys.count == 2)
        #expect(keys.allSatisfy { $0.hasPrefix("suwa.recs.no.v1.") })
    }

    @Test func theLibraryCheckAsksWhichOfTheIdsAreInTheLibrary() async throws {
        defer { RecsFixture.clearServer(key) }
        server.respond("SuwaDiscardLibrary", .success(DiscardFixture.libraryAnswer([7])))
        let inLibrary = try await discards().inLibrary(ids: [291, 7])
        #expect(inLibrary == [7])
        #expect(server.variables("SuwaDiscardLibrary").first?["ids"] as? [Int] == [291, 7])
    }
}

// MARK: The store (R11, R12, R14)

@MainActor
@Suite(.serialized) struct SuwayomiDiscardStoreTests {
    let key = "suwayomi.recs-d2"
    let server = SuwayomiFakeServer()

    private func store(
        deadline: TimeInterval = 10,
        directory: URL? = nil,
        appLibrary: @escaping SuwayomiDiscardStore.AppLibrary = { Set($0) }
    ) -> SuwayomiDiscardStore {
        RecsFixture.setServer(key)
        return SuwayomiDiscardStore(
            parentKey: key, transport: server.transport, cacheDirectory: directory, deadline: deadline, appLibrary: appLibrary
        )
    }

    private func respondOk() {
        server.respond("SuwaDiscardInfo", .success(DiscardFixture.infoAnswer()))
        server.respond("SuwaDiscardSet", .success(DiscardFixture.setAnswer()))
        server.respond("SuwaDiscardDelete", .success(DiscardFixture.deleteAnswer()))
        server.respond("SuwaDiscardCheck", .success(DiscardFixture.checkAnswer(stored: false)))
        server.respond("SuwaDiscardLibrary", .success(DiscardFixture.libraryAnswer([])))
    }

    @Test func discardingHidesAtOnceAndKeepsItOnceSaved() async {
        defer { RecsFixture.clearServer(key) }
        respondOk()
        let store = store()
        let task = Task { await store.discard(mangaId: 291, title: "Extiendo mi vida", serverSourceId: RecsFixture.insanos) }
        await Task.yield()
        #expect(store.isDiscarded(mangaId: 291, title: "Extiendo mi vida", serverSourceId: RecsFixture.insanos))
        #expect(await task.value)
        #expect(store.isDiscarded(mangaId: 291, title: "Extiendo mi vida", serverSourceId: RecsFixture.insanos))
        #expect(store.count == 1)
        #expect(store.discards[291]?.url == "/series/extiendo")
    }

    @Test func aFailedSaveGivesTheMangaBack() async {
        defer { RecsFixture.clearServer(key) }
        respondOk()
        server.respond("SuwaDiscardSet", .failure(URLError(.notConnectedToInternet)))
        server.respond("SuwaDiscardCheck", .failure(URLError(.notConnectedToInternet)))
        let store = store()
        #expect(await store.discard(mangaId: 291, title: "Extiendo mi vida", serverSourceId: RecsFixture.insanos) == false)
        #expect(!store.isDiscarded(mangaId: 291, title: "Extiendo mi vida", serverSourceId: RecsFixture.insanos))
        #expect(store.discards.isEmpty)
    }

    @Test func aSaveWithErrorsInAnHttp200GivesTheMangaBack() async {
        defer { RecsFixture.clearServer(key) }
        respondOk()
        server.respond("SuwaDiscardSet", .success(DiscardFixture.errors))
        let store = store()
        #expect(await store.discard(mangaId: 291, title: "Extiendo mi vida", serverSourceId: RecsFixture.insanos) == false)
        #expect(store.discards.isEmpty)
    }

    @Test func restoringTheManga() async {
        defer { RecsFixture.clearServer(key) }
        respondOk()
        let store = store()
        await store.discard(mangaId: 291, title: "Extiendo mi vida", serverSourceId: RecsFixture.insanos)
        #expect(await store.restore(mangaId: 291))
        #expect(store.discards.isEmpty)
        #expect(server.count("SuwaDiscardDelete") == 1)
    }

    // R4: who is hidden

    @Test func theIdCountsOnlyWithTheSameSourceAndTheTitleCountsWhateverTheId() async {
        defer { RecsFixture.clearServer(key) }
        respondOk()
        let store = store()
        await store.discard(mangaId: 291, title: "Extiendo Mi Vida", serverSourceId: RecsFixture.insanos)
        #expect(store.isDiscarded(mangaId: 291, title: "Otro título", serverSourceId: RecsFixture.insanos))
        // restored copy: another id and another source, the same title
        #expect(store.isDiscarded(mangaId: 5000, title: "¡Extiendo mi vida!", serverSourceId: RecsFixture.olympus))
        // same id but another source (ids changed after a restore): an innocent manga
        #expect(!store.isDiscarded(mangaId: 291, title: "Otro título", serverSourceId: RecsFixture.olympus))
        #expect(!store.isDiscarded(mangaId: 1, title: "Otro título", serverSourceId: RecsFixture.insanos))
    }

    @Test func aDiscardWithoutSourceNorTitleCountsByIdAloneAndNotByEmptyTitle() async {
        defer { RecsFixture.clearServer(key) }
        respondOk()
        let store = store()
        let token = store.beginRead()
        await store.apply(serverDiscards: [.init(mangaId: 7, at: nil, title: nil, sourceId: nil, url: nil)], readToken: token)
        #expect(store.isDiscarded(mangaId: 7, title: "Lo que sea", serverSourceId: RecsFixture.olympus))
        #expect(!store.isDiscarded(mangaId: 8, title: "!!!", serverSourceId: RecsFixture.olympus))
        #expect(!store.isDiscarded(mangaId: 8, title: "", serverSourceId: RecsFixture.olympus))
    }

    // R12: races

    @Test func undoWhileTheSaveIsInFlightEndsRestored() async {
        defer { RecsFixture.clearServer(key) }
        respondOk()
        server.respond("SuwaDiscardSet", delay: 0.4, .success(DiscardFixture.setAnswer()))
        let store = store()
        let saving = Task { await store.discard(mangaId: 291, title: "Extiendo mi vida", serverSourceId: RecsFixture.insanos) }
        _ = try? await eventually("the write is on its way") { server.count("SuwaDiscardSet") == 1 }
        let undoing = Task { await store.restore(mangaId: 291) }
        await Task.yield()
        #expect(!store.isDiscarded(mangaId: 291, title: "Extiendo mi vida", serverSourceId: RecsFixture.insanos))
        _ = await saving.value
        _ = await undoing.value
        // the last intention wins and the writes went in series: set, then delete
        #expect(server.count("SuwaDiscardSet") == 1)
        #expect(server.count("SuwaDiscardDelete") == 1)
        #expect(!store.isDiscarded(mangaId: 291, title: "Extiendo mi vida", serverSourceId: RecsFixture.insanos))
        #expect(store.discards.isEmpty)
    }

    @Test func aReadStartedBeforeAWriteDoesNotUndoIt() async {
        defer { RecsFixture.clearServer(key) }
        respondOk()
        let store = store()
        let token = store.beginRead()
        await store.discard(mangaId: 291, title: "Extiendo mi vida", serverSourceId: RecsFixture.insanos)
        // the read left before the write and comes back without it
        await store.apply(serverDiscards: [], readToken: token)
        #expect(store.isDiscarded(mangaId: 291, title: "Extiendo mi vida", serverSourceId: RecsFixture.insanos))
        // a read started after it does see the server's truth
        let later = store.beginRead()
        await store.apply(serverDiscards: [], readToken: later)
        #expect(store.discards.isEmpty)
    }

    @Test func aTimeoutReadsTheKeyAgainBeforeDecidingIfItWasSaved() async {
        defer { RecsFixture.clearServer(key) }
        respondOk()
        server.respond("SuwaDiscardSet", delay: 3, .success(DiscardFixture.setAnswer()))
        server.respond("SuwaDiscardCheck", .success(DiscardFixture.checkAnswer(stored: true)))
        let store = store(deadline: 0.3)
        let saved = await store.discard(mangaId: 291, title: "Extiendo mi vida", serverSourceId: RecsFixture.insanos)
        #expect(saved)
        #expect(server.count("SuwaDiscardCheck") == 1)
        #expect(store.isDiscarded(mangaId: 291, title: "Extiendo mi vida", serverSourceId: RecsFixture.insanos))
    }

    @Test func aTimeoutWithTheKeyNotStoredGivesTheMangaBack() async {
        defer { RecsFixture.clearServer(key) }
        respondOk()
        server.respond("SuwaDiscardSet", delay: 3, .success(DiscardFixture.setAnswer()))
        server.respond("SuwaDiscardCheck", .success(DiscardFixture.checkAnswer(stored: false)))
        let store = store(deadline: 0.3)
        #expect(await store.discard(mangaId: 291, title: "Extiendo mi vida", serverSourceId: RecsFixture.insanos) == false)
        #expect(store.discards.isEmpty)
    }

    // R14, D8

    @Test func readingDropsTheDiscardsOfMangaAlreadyInTheLibrary() async {
        defer { RecsFixture.clearServer(key) }
        respondOk()
        server.respond("SuwaDiscardLibrary", .success(DiscardFixture.libraryAnswer([7])))
        let store = store()
        let token = store.beginRead()
        await store.apply(serverDiscards: [
            .init(mangaId: 7, at: nil, title: "Ya la tengo", sourceId: RecsFixture.olympus, url: nil),
            .init(mangaId: 291, at: nil, title: "Extiendo", sourceId: RecsFixture.insanos, url: nil)
        ], readToken: token)
        #expect(store.discards.keys.sorted() == [291])
        #expect(server.count("SuwaDiscardDelete") == 1)
    }

    @Test func addingToTheLibraryDeletesTheDiscard() async {
        defer { RecsFixture.clearServer(key) }
        respondOk()
        let store = store()
        await store.discard(mangaId: 291, title: "Extiendo mi vida", serverSourceId: RecsFixture.insanos)
        store.libraryAdded(mangaId: 291)
        #expect(store.discards.isEmpty)
        _ = try? await eventually("the delete reached the server") { server.count("SuwaDiscardDelete") == 1 }
        #expect(server.count("SuwaDiscardDelete") == 1)
    }

    // R11: one owner, with a copy in Caches/

    @Test func theCopyInCachesSurvivesAnotherSession() async throws {
        defer { RecsFixture.clearServer(key) }
        respondOk()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("discards-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = store(directory: directory)
        await first.discard(mangaId: 291, title: "Extiendo mi vida", serverSourceId: RecsFixture.insanos)
        let second = store(directory: directory)
        #expect(second.isDiscarded(mangaId: 291, title: "Extiendo mi vida", serverSourceId: RecsFixture.insanos))
        #expect(second.count == 1)
    }

    @Test func theSameConnectionSharesOneStore() {
        let first = SuwayomiDiscardStore.shared(for: "suwayomi.recs-d3")
        let second = SuwayomiDiscardStore.shared(for: "suwayomi.recs-d3")
        let other = SuwayomiDiscardStore.shared(for: "suwayomi.recs-d4")
        #expect(first === second)
        #expect(first !== other)
    }
}
