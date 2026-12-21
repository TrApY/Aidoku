//
//  SuwayomiRecsDiscards.swift
//  Aidoku
//
//  SUWA-45: «No me interesa». One global meta per discarded manga on the Suwayomi server.
//

import AidokuRunner
import Foundation

/// A discarded manga as the server keeps it (`suwa.recs.no.v1.<mangaId>`).
struct SuwayomiDiscard: Codable, Equatable, Sendable, Identifiable {
    let mangaId: Int
    let at: String?
    let title: String?
    let sourceId: String?
    let url: String?

    var id: Int { mangaId }
}

/// Key and value of a discard (D1).
enum SuwayomiDiscardCodec {
    static let prefix = "suwa.recs.no.v1."

    static func key(_ mangaId: Int) -> String {
        ""
    }

    static func mangaId(ofKey key: String) -> Int? {
        nil
    }

    static func encode(title: String, sourceId: String, url: String, at: String) -> String {
        ""
    }

    static func decode(key: String, value: String?) -> SuwayomiDiscard? {
        nil
    }
}

/// Writes and reads the discards. Only these mutations, only with this key prefix (D24).
struct SuwayomiRecsDiscards: Sendable {
    let parentKey: String
    let helper: SuwayomiHelper
    let deadline: TimeInterval

    init(parentKey: String, transport: SuwayomiHelper.Transport? = nil, deadline: TimeInterval = SuwayomiRecs.timeout) {
        self.parentKey = parentKey
        self.helper = SuwayomiHelper(sourceKey: parentKey, transport: transport)
        self.deadline = deadline
    }

    func save(mangaId: Int, now: Date = Date()) async throws -> SuwayomiDiscard {
        throw SourceError.networkError
    }

    func delete(mangaId: Int) async throws {
        throw SourceError.networkError
    }

    func read() async throws -> [SuwayomiDiscard] {
        throw SourceError.networkError
    }

    func isStored(mangaId: Int) async throws -> Bool {
        throw SourceError.networkError
    }

    func inLibrary(ids: [Int]) async throws -> Set<Int> {
        throw SourceError.networkError
    }
}

/// The only owner of the discards of one connection (R11).
@MainActor
final class SuwayomiDiscardStore: ObservableObject {
    /// What is shown as discarded: the server's plus the local pending ones.
    @Published private(set) var discards: [Int: SuwayomiDiscard] = [:]

    init(
        parentKey: String,
        transport: SuwayomiHelper.Transport? = nil,
        cacheDirectory: URL? = nil,
        deadline: TimeInterval = SuwayomiRecs.timeout,
        now: @escaping () -> Date = Date.init
    ) {}

    static func shared(for parentKey: String) -> SuwayomiDiscardStore {
        SuwayomiDiscardStore(parentKey: parentKey)
    }

    var count: Int { 0 }

    func isDiscarded(mangaId: Int, title: String, serverSourceId: String) -> Bool {
        false
    }

    func beginRead() -> Int {
        0
    }

    func apply(serverDiscards: [SuwayomiDiscard], readToken: Int) async {}

    @discardableResult
    func discard(mangaId: Int, title: String, serverSourceId: String) async -> Bool {
        false
    }

    @discardableResult
    func restore(mangaId: Int) async -> Bool {
        false
    }

    func libraryAdded(mangaId: Int) {}
}
