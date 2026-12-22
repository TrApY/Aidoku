//
//  NewChaptersWorld.swift
//  AidokuTests
//
//  SUWA-50: a Suwayomi server with a library of its own behind SuwayomiFakeServer, the app's store with the same
//  series, a clock, a network and a notification centre. What each check asks, writes and notifies is counted.
//

import AidokuRunner
import CoreData
import Foundation
import Testing
import UserNotifications

@testable import Aidoku

/// A value shared between the test and what it gives to the code.
final class Box<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }

    func change(_ block: (inout Value) -> Void) { lock.withLock { block(&stored) } }
}

final class NewChaptersWorld: @unchecked Sendable {
    struct Chapter: Sendable {
        var id: Int
        var manga: Int
        var number: Float
        var fetchedAt: Int
        var scanlator: String?
        var isRead = false
    }

    struct Backend: Sendable {
        var library: Set<Int> = []
        var initialized: Set<Int> = []
        var chapters: [Chapter] = []
        /// The answers to reading these series are errors.
        var broken: Set<Int> = []
        /// Nothing answers.
        var isDown = false
        /// Only the question of the new chapters fails.
        var newsIsDown = false
        /// Asked for the new chapters, it waits until this is false.
        var holdsNews = false
        var holdsSeries: Set<Int> = []
    }

    let connection = "suwayomi.s50\(UUID().uuidString.prefix(8))"
    var sourceKey: String { "\(connection).1" }
    let store: FixtureStore
    let server = SuwayomiFakeServer()
    let backend = Box(Backend())
    let time = Box(Date(timeIntervalSince1970: 1_800_000_000))
    let network = Box(NetworkDataType.wifi)
    let onlyOnWifi = Box(true)
    let downloadsOnlyOnWifi = Box(false)
    let skipOptions = Box<[String]>([])
    let excluded = Box<[String]>([])
    let readerIsOpen = Box(false)
    let notificationsOn = Box(true)
    let sourcesLoaded = Box(true)
    let requests = Box<[UNNotificationRequest]>([])
    let submitted = Box<[Date]>([])
    let cancelled = Box(0)
    let libraryChanges = Box(0)
    let ahead = Box<[String]>([])
    /// What was saved as waiting for its download ahead while it was being asked for.
    let aheadWhileAsking = Box<[Set<Int>]>([])
    /// Runs while a download ahead is being asked for.
    let whileAsking = Box<(@Sendable () -> Void)?>(nil)
    /// Times a source was asked for: right before a series waits for its turn to be written.
    let sourcesAsked = Box(0)
    /// Openings that got to look whether the reader is open.
    let openings = Box(0)
    let saved = Box<[String: Data]>([:])
    let limitReached = Box(false)
    let writes = SuwayomiSearchLimiter(limit: 1)
    /// The server's clock when the world starts.
    static let start = 1_700_000_000

    init(series: Int = 0) async throws {
        store = try await CoreDataFixture().make()
        setAddress("https://suwayomi.example:4567")
        server.answer("GetNewChapters") { [backend] variables in
            while backend.value.holdsNews, !Task.isCancelled { try await Task.sleep(for: .milliseconds(5)) }
            try Task.checkCancellation()
            return try Self.news(backend.value, since: Int(variables["since"] ?? "") ?? 0)
        }
        server.answer("GetMangaUpdate") { [backend] variables in
            let id = Int(variables["mangaId"] ?? "") ?? 0
            while backend.value.holdsSeries.contains(id), !Task.isCancelled { try await Task.sleep(for: .milliseconds(5)) }
            try Task.checkCancellation()
            return try Self.series(backend.value, id)
        }
        for id in 0..<series { await add(id + 1) }
    }

    func setAddress(_ address: String) { UserDefaults.standard.set(address, forKey: "\(connection).server") }

    func close() async {
        UserDefaults.standard.removeObject(forKey: "\(connection).server")
        SuwayomiConnections.shared.unregister(sourceKey)
        await store.tearDown()
    }

    // MARK: The server

    private static func json(_ object: Any) throws -> Data { try JSONSerialization.data(withJSONObject: ["data": object]) }

    private static func news(_ backend: Backend, since: Int) throws -> Data {
        if backend.isDown || backend.newsIsDown { throw URLError(.cannotConnectToHost) }
        let nodes = backend.chapters.filter { backend.library.contains($0.manga) && $0.fetchedAt > since }.sorted { $0.fetchedAt > $1.fetchedAt }
        return try json([
            "chapters": ["nodes": nodes.map { chapter -> [String: Any] in
                [
                    "id": chapter.id, "mangaId": chapter.manga, "chapterNumber": chapter.number, "scanlator": chapter.scanlator ?? NSNull(),
                    "fetchedAt": String(chapter.fetchedAt), "isRead": chapter.isRead, "manga": ["title": "Servidor \(chapter.manga)"]
                ]
            }],
            "library": ["nodes": backend.library.map { ["id": $0] }],
            "newest": ["nodes": backend.chapters.map(\.fetchedAt).max().map { [["fetchedAt": String($0)]] } ?? []]
        ])
    }

    private static func series(_ backend: Backend, _ id: Int) throws -> Data {
        if backend.isDown { throw URLError(.cannotConnectToHost) }
        if backend.broken.contains(id) { return Data(#"{"errors":[{"message":"no such manga"}],"data":null}"#.utf8) }
        let chapters = backend.chapters.filter { $0.manga == id }.sorted { $0.number > $1.number }
        return try json([
            "manga": ["id": id, "initialized": backend.initialized.contains(id), "inLibrary": backend.library.contains(id)],
            "chapters": ["nodes": chapters.enumerated().map { index, chapter -> [String: Any] in
                [
                    "id": chapter.id, "url": "/\(chapter.id)", "chapterNumber": chapter.number, "name": "Capítulo \(chapter.number)",
                    "uploadDate": "1700000000000", "scanlator": chapter.scanlator ?? NSNull(), "sourceOrder": chapters.count - index, "mangaId": id
                ]
            }]
        ])
    }

    /// The server finds a chapter `seconds` after the start of the world. Its id is `manga * 1000 + number`.
    @discardableResult
    func find(_ manga: Int, _ number: Float, at seconds: Int, scanlator: String? = "Olympus", read: Bool = false, id: Int? = nil) -> Int {
        let id = id ?? manga * 1000 + Int(number)
        backend.change {
            $0.chapters.append(.init(
                id: id, manga: manga, number: number, fetchedAt: Self.start + seconds, scanlator: scanlator, isRead: read
            ))
        }
        return id
    }

    // MARK: The app

    func identifier(_ manga: Int, source: String? = nil) -> MangaIdentifier {
        .init(sourceKey: source ?? sourceKey, mangaKey: String(manga))
    }

    func chapter(_ id: Int, of manga: Int) -> ChapterIdentifier {
        .init(sourceKey: sourceKey, mangaKey: String(manga), chapterKey: String(id))
    }

    /// In the library of both with chapters 1 to `count`, found long ago.
    func add(
        _ manga: Int, count: Int = 3, at seconds: Int = -100_000, inServerLibrary: Bool = true, status: AidokuRunner.PublishingStatus = .ongoing
    ) async {
        if inServerLibrary { backend.change { $0.library.insert(manga) } }
        backend.change { $0.initialized.insert(manga) }
        for number in 0..<count { find(manga, Float(number + 1), at: seconds) }
        await addToApp(manga, status: status)
    }

    /// In the app's library, with the chapters the server has now.
    func addToApp(_ manga: Int, status: AidokuRunner.PublishingStatus = .ongoing) async {
        let id = identifier(manga)
        let entry = AidokuRunner.Manga(sourceKey: id.sourceKey, key: id.mangaKey, title: "Serie \(manga)", status: status)
        let chapters = (try? await source().getMangaUpdate(manga: entry, needsDetails: false, needsChapters: true))?.chapters ?? []
        await store.repos.library.add(entry, chapters: chapters, defaultCategory: nil, adoptChapterFlags: nil)
        reads = server.count("GetMangaUpdate")
    }

    /// Reads made by the setup, not by the check.
    private var reads = 0
    /// The series read from the server since the setup (or since the last `forget`).
    var seriesRead: [Int] { server.variables("GetMangaUpdate").dropFirst(reads).compactMap { $0["mangaId"] as? Int } }
    private var asked = 0
    var questions: Int { server.count("GetNewChapters") - asked }

    func forget() {
        reads = server.count("GetMangaUpdate")
        asked = server.count("GetNewChapters")
        requests.value = []
        libraryChanges.value = 0
    }

    func stored(_ manga: Int) async -> [String] {
        await store.repos.chapters.chapters(of: identifier(manga)).map(\.key)
    }

    func source() -> AidokuRunner.Source {
        let config = SuwayomiServerSourceConfig(
            key: sourceKey, parentKey: connection, serverSourceId: "1", name: "Olympus", lang: "es", iconUrl: "", isNsfw: false,
            supportsLatest: true, available: true
        )
        SuwayomiConnections.shared.register(child: config) // the runner finds the address under the connection's key
        let runner = SuwayomiSourceRunner(
            sourceKey: sourceKey, name: "Olympus", server: "", serverSource: config, transport: server.transport
        )
        return .init(key: sourceKey, name: "Olympus", version: 1, contentRating: .safe, runner: runner)
    }

    /// Mutations the server got.
    var mutations: Int {
        ["FetchManga", "FetchChapters", "AddToServerLibrary", "RemoveFromServerLibrary", "MarkChaptersRead"].map(server.count).reduce(0, +)
    }

    // MARK: The check

    var center: NotificationManager.Center {
        .init(isAuthorized: { true }, add: { [requests] request in requests.change { $0.append(request) } })
    }

    var notifications: NotificationManager { .init(center: center, enabled: { [notificationsOn] in notificationsOn.value }) }

    /// The titles notified.
    var notified: [String] { requests.value.map(\.content.title).sorted() }

    /// A check as the app launched now has it: the state comes from what was saved.
    func check(cellular: RereadOnCellular = .whenOpeningApp) -> NewChaptersCheck {
        let source = source()
        let (connection, server, store) = (connection, server, store)
        return NewChaptersCheck(environment: .init(
            connections: { [.init(key: connection)] },
            helper: { SuwayomiHelper(sourceKey: $0, transport: server.transport) },
            repositories: { store.repos },
            source: { [sourcesLoaded, sourcesAsked] key in
                sourcesAsked.change { $0 += 1 }
                return sourcesLoaded.value && key == source.key ? source : nil
            },
            waitForSources: {},
            network: { [network] in network.value },
            onlyOnWifi: { [onlyOnWifi] in onlyOnWifi.value },
            cellular: cellular,
            skipOptions: { [skipOptions] in skipOptions.value },
            excludedCategories: { [excluded] in excluded.value },
            isReaderOpen: { [readerIsOpen, openings] in
                openings.change { $0 += 1 }
                return readerIsOpen.value
            },
            canDownload: { [network, downloadsOnlyOnWifi] in
                DownloadAheadPlanner.canQueue(onlyOnWifi: downloadsOnlyOnWifi.value, connection: network.value)
            },
            ensureAhead: { [weak self, ahead, aheadWhileAsking, whileAsking] manga in
                ahead.change { $0.append(manga.key) }
                aheadWhileAsking.change { $0.append(self?.state?.ahead ?? []) }
                whileAsking.value?()
            },
            libraryChanged: { [libraryChanges] in libraryChanges.change { $0 += 1 } },
            notifications: notifications,
            writes: writes,
            scheduler: .init(
                submit: { [submitted] date in submitted.change { $0.append(date) } },
                cancel: { [cancelled] in cancelled.change { $0 += 1 } }
            ),
            load: { [saved] in saved.value[$0] },
            save: { [saved] key, data in saved.change { $0[key] = data } },
            now: { [time] in time.value },
            sleep: { [limitReached] _ in
                while !limitReached.value, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
            }
        ))
    }

    /// What was saved, as the next launch reads it.
    var state: NewChaptersState? {
        saved.value[NewChaptersCheck.stateKey(connection)].flatMap { try? JSONDecoder().decode(NewChaptersState.self, from: $0) }
    }

    /// Seeded, with nothing left to read, and nothing counted yet.
    func seeded(cellular: RereadOnCellular = .whenOpeningApp) async -> NewChaptersCheck {
        let check = check(cellular: cellular)
        await check.run(.background)
        forget()
        return check
    }
}
