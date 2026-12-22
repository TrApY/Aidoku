//
//  MigrationCancelTests.swift
//  AidokuTests
//
//  SUWA-53 M1-M3: a destination that doesn't answer, or has no chapters, changes nothing of the original; the report
//  says which entries were not migrated and why, and the screen says it (and stays open where it has to).
//

import AidokuRunner
import CoreData
import Foundation
import SwiftUI
import Testing
import UIKit

@testable import Aidoku

/// A destination source that answers whatever the test says.
final class MigrationTestRunner: AidokuRunner.Runner, @unchecked Sendable {
    let features = AidokuRunner.SourceFeatures()
    private let answer: @Sendable (AidokuRunner.Manga) throws -> [AidokuRunner.Chapter]?

    init(answer: @escaping @Sendable (AidokuRunner.Manga) throws -> [AidokuRunner.Chapter]?) {
        self.answer = answer
    }

    func getSearchMangaList(query: String?, page: Int, filters: [AidokuRunner.FilterValue]) async throws -> AidokuRunner.MangaPageResult {
        .init(entries: [], hasNextPage: false)
    }

    func getMangaUpdate(manga: AidokuRunner.Manga, needsDetails: Bool, needsChapters: Bool) async throws -> AidokuRunner.Manga {
        var manga = manga
        let chapters = try answer(manga)
        if needsChapters { manga.chapters = chapters }
        return manga
    }

    func getPageList(manga: AidokuRunner.Manga, chapter: AidokuRunner.Chapter) async throws -> [AidokuRunner.Page] { [] }

    static func source(_ key: String, answer: @escaping @Sendable (AidokuRunner.Manga) throws -> [AidokuRunner.Chapter]?) -> AidokuRunner.Source {
        .init(key: key, name: "Fuente \(key)", version: 1, contentRating: .safe, runner: MigrationTestRunner(answer: answer))
    }
}

/// Entries on the test host's store with keys of their own, and everything a migration could take from them.
struct MigrationWorld {
    let key = "suwayomi.s53.\(UUID().uuidString)"
    let category = "S53 \(UUID().uuidString)"
    let tracker = MigrationFakeTracker()
    let deleted = DeletedDownloads()
    let server = SuwayomiFakeServer()
    let tasks = MigrationServerTasks()
    let sort = ChapterSortChoice(option: ChapterSortOption.sourceOrder.rawValue, ascending: true)

    struct State: Equatable {
        var inLibrary: Bool
        var history: [String: Int]
        var categories: [String]
        var tracks: [String]
        var readingMode: String?
        var sort: ChapterSortChoice?
    }

    func manga(_ source: String, _ mangaKey: String) -> AidokuRunner.Manga {
        .init(sourceKey: "\(key).\(source)", key: mangaKey, title: "\(source) \(mangaKey)")
    }

    static func chapters(_ prefix: String, _ numbers: ClosedRange<Int>) -> [AidokuRunner.Chapter] {
        numbers.reversed().map { .init(key: "\(prefix)\($0)", chapterNumber: Float($0)) }
    }

    /// In the library: chapter 1 read, chapter 2 at page 4, a category, a track, a reading mode and an order.
    func add(_ manga: AidokuRunner.Manga) async {
        let id = manga.identifier
        UserDefaults.standard.set("https://suwayomi.example:4567", forKey: "\(id.sourceKey).server")
        await MangaManager.shared.addToLibrary(manga: manga, chapters: Self.chapters("o", 1...3), bindTrackers: false)
        await CoreDataManager.shared.container.performBackgroundTask { context in
            func chapter(_ key: String) -> ChapterIdentifier { .init(sourceKey: id.sourceKey, mangaKey: id.mangaKey, chapterKey: key) }
            CoreDataManager.shared.setCompleted(chapterIds: [chapter("o1")], context: context)
            CoreDataManager.shared.setProgress(4, chapterId: chapter("o2"), totalPages: 20, context: context)
            try? context.save()
        }
        if await !DataRepositories.shared.categories.titles(includeFilterGroups: false).contains(category) {
            await DataRepositories.shared.categories.create(title: category)
        }
        await DataRepositories.shared.categories.assign([id], add: [category])
        await DataRepositories.shared.tracks.add(TrackItem(
            id: "t-\(id.mangaKey)", trackerId: tracker.id, mangaId: id, title: manga.title, chapterOffset: 0
        ))
        UserDefaults.standard.set("webtoon", forKey: "Reader.readingMode.\(id)")
        let lastSort = UserDefaults.standard.object(forKey: ChapterSortMemory.defaultKey)
        ChapterSortMemory.record(sort, for: id)
        UserDefaults.standard.set(lastSort, forKey: ChapterSortMemory.defaultKey)
    }

    func state(_ manga: AidokuRunner.Manga) async -> State {
        let id = manga.identifier
        return State(
            inLibrary: await DataRepositories.shared.library.contains(id),
            history: await DataRepositories.shared.history.readingHistory(of: id).mapValues(\.page),
            categories: await DataRepositories.shared.categories.categories(of: id),
            tracks: await DataRepositories.shared.tracks.items(of: id).map(\.id),
            readingMode: UserDefaults.standard.string(forKey: "Reader.readingMode.\(id)"),
            sort: ChapterSortMemory.local(for: id)
        )
    }

    /// As `add` leaves an entry.
    func untouched(_ manga: AidokuRunner.Manga) -> State {
        State(
            inLibrary: true, history: ["o1": -1, "o2": 4], categories: [category], tracks: ["t-\(manga.key)"],
            readingMode: "webtoon", sort: sort
        )
    }

    /// The sources by the last part of their key; one that isn't here is not installed.
    func environment(
        policy: MigrationShortfallPolicy = .allow,
        _ sources: [String: @Sendable (AidokuRunner.Manga) throws -> [AidokuRunner.Chapter]?]
    ) -> MigrationEnvironment {
        let (tracker, deleted, key) = (tracker, deleted, key)
        server.respond("GetInLibrary", .success(Data(#"{"data":{"manga":{"inLibrary":true}}}"#.utf8)))
        server.respond("RemoveFromServerLibrary", .success(Data(#"{"data":{"updateManga":{"manga":{"id":1,"inLibrary":false}}}}"#.utf8)))
        return .init(
            trackerLookup: { $0 == tracker.id ? tracker : nil },
            suwayomiTracker: SuwayomiTracker(api: SuwayomiApi(transport: server.transport)),
            deleteDownloads: { deleted.add($0) },
            bindEnhancedTrackers: false,
            serverTasks: tasks,
            serverQueue: MigrationServerQueue(),
            source: { sourceKey in
                sources.first { sourceKey == "\(key).\($0.key)" }.map { MigrationTestRunner.source(sourceKey, answer: $0.value) }
            },
            shortfallPolicy: policy
        )
    }

    /// Requests that would change something on the server.
    var serverWrites: Int {
        ["AddToServerLibrary", "RemoveFromServerLibrary", "MarkChaptersRead", "UpdateChapterProgress"].map(server.count).reduce(0, +)
    }

    func cleanUp(_ manga: [AidokuRunner.Manga]) async {
        for id in manga.map(\.identifier) {
            await MangaManager.shared.removeFromLibrary(mangaId: id)
            await DataRepositories.shared.history.removeAll(of: id)
            await DataRepositories.shared.tracks.remove(trackerId: tracker.id, manga: id)
            ChapterSortMemory.forgetLocal(id)
            UserDefaults.standard.removeObject(forKey: "Reader.readingMode.\(id)")
            UserDefaults.standard.removeObject(forKey: "\(id.sourceKey).server")
        }
        await DataRepositories.shared.categories.remove(title: category)
    }
}

/// Counts the `.migratedManga` of some entries while it is alive.
final class MigratedSpy: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [MangaIdentifier] = []
    private var observer: NSObjectProtocol?
    var ids: [MangaIdentifier] { lock.withLock { seen } }

    init(key: String) {
        observer = NotificationCenter.default.addObserver(forName: .migratedManga, object: nil, queue: nil) { [weak self] note in
            guard let pair = note.object as? (from: AidokuRunner.Manga, to: AidokuRunner.Manga), pair.from.sourceKey.hasPrefix(key) else { return }
            self?.lock.withLock { self?.seen.append(pair.from.identifier) }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }
}

/// In the suite of the other migrations on the app's store: they share its categories, and removing one renumbers the
/// others (a migration running at that moment could not be saved).
extension MigrationEffectsTests {
    @Suite(.serialized) struct MigrationCancelTests {
        let world = MigrationWorld()

        private func migrate(
            options: MigrationOptions = .init(),
            _ pairs: [(AidokuRunner.Manga, AidokuRunner.Manga)],
            withChapters: [MangaIdentifier: [AidokuRunner.Chapter]] = [:],
            environment: MigrationEnvironment
        ) async -> MigrationReport {
            let report = await MangaManager.shared.migrate(
                options: options,
                fromSeries: pairs.map(\.0),
                toSeries: Dictionary(uniqueKeysWithValues: pairs.map { ($0.0.identifier, $0.1) }),
                withChapters: withChapters,
                environment: environment
            )
            await world.tasks.waitAll()
            return report
        }

        // MARK: 1

        @Test(arguments: [false, true])
        func aDestinationThatDoesNotAnswerChangesNothing(keepOriginal: Bool) async {
            let (old, new) = (world.manga("vieja", "1"), world.manga("nueva", "2"))
            await world.add(old)
            let spy = MigratedSpy(key: world.key)
            let report = await migrate(options: .init(keepOriginal: keepOriginal), [(old, new)], environment: world.environment([
                "nueva": { _ in throw URLError(.timedOut) }
            ]))
            #expect(await world.state(old) == world.untouched(old))
            #expect(await !DataRepositories.shared.library.contains(new.identifier))
            #expect(await !DataRepositories.shared.manga.contains(new.identifier))
            #expect(UserDefaults.standard.object(forKey: "Reader.readingMode.\(new.identifier)") == nil)
            #expect(world.deleted.ids.isEmpty)
            #expect(world.serverWrites < 1)
            #expect(spy.ids.isEmpty)
            #expect(report.migrated.isEmpty)
            #expect(report.failures.map(\.reason) == [.noResponse])
            #expect(report.failures.first?.destination.identifier == new.identifier)
            #expect(report.failures.first?.sourceName == "Fuente \(world.key).nueva")
            await world.cleanUp([old, new])
        }

        @Test func aCancelledRequestChangesNothing() async {
            let (old, new) = (world.manga("vieja", "1"), world.manga("nueva", "2"))
            await world.add(old)
            let report = await migrate([(old, new)], environment: world.environment(["nueva": { _ in throw CancellationError() }]))
            #expect(await world.state(old) == world.untouched(old))
            #expect(report.failures.map(\.reason) == [.noResponse])
            await world.cleanUp([old, new])
        }

        // MARK: 2

        @Test(arguments: [false, true])
        func aDestinationWithoutChaptersChangesNothing(keepOriginal: Bool) async {
            let (old, new) = (world.manga("vieja", "1"), world.manga("nueva", "2"))
            await world.add(old)
            for chapters in [nil, []] as [[AidokuRunner.Chapter]?] {
                let report = await migrate(options: .init(keepOriginal: keepOriginal), [(old, new)], environment: world.environment(["nueva": { _ in chapters }]))
                #expect(await world.state(old) == world.untouched(old))
                #expect(await !DataRepositories.shared.library.contains(new.identifier))
                #expect(report.failures.map(\.reason) == [.noChapters])
            }
            // the empty list can also come from outside
            let report = await migrate(
                options: .init(keepOriginal: keepOriginal), [(old, new)], withChapters: [old.identifier: []],
                environment: world.environment(["nueva": { _ in MigrationWorld.chapters("n", 1...4) }])
            )
            #expect(await world.state(old) == world.untouched(old))
            #expect(await !DataRepositories.shared.library.contains(new.identifier))
            #expect(report.failures.map(\.reason) == [.noChapters])
            #expect(world.deleted.ids.isEmpty)
            #expect(world.serverWrites < 1)
            await world.cleanUp([old, new])
        }

        /// The guard is in the migration of one entry too, whoever calls it.
        @Test func oneEntryWithoutChaptersIsRefusedBeforeTheFirstWrite() async {
            let (old, new) = (world.manga("vieja", "1"), world.manga("nueva", "2"))
            await world.add(old)
            var reasons: [MigrationFailure.Reason] = []
            let result = await MangaManager.migrate(
                options: .init(), from: old, to: new, withChapters: [], environment: world.environment([:]), onFailure: { reasons.append($0) }
            )
            #expect(result == nil)
            #expect(reasons == [.noChapters])
            #expect(await world.state(old) == world.untouched(old))
            await world.cleanUp([old, new])
        }

        // MARK: 3

        @Test func theOthersOfTheLotAreMigrated() async {
            let (good, bad) = (world.manga("vieja", "1"), world.manga("vieja", "2"))
            let (goodNew, badNew) = (world.manga("nueva", "3"), world.manga("caida", "4"))
            await world.add(good)
            await world.add(bad)
            let report = await migrate([(good, goodNew), (bad, badNew)], environment: world.environment([
                "nueva": { _ in MigrationWorld.chapters("n", 1...4) },
                "caida": { _ in throw URLError(.cannotConnectToHost) }
            ]))
            #expect(await world.state(goodNew).inLibrary)
            #expect(await world.state(goodNew).history == ["n1": -1, "n2": 4])
            #expect(await !world.state(good).inLibrary)
            #expect(await world.state(bad) == world.untouched(bad))
            #expect(report.migrated.map(\.from.identifier) == [good.identifier])
            #expect(report.failures.map(\.series.identifier) == [bad.identifier])
            #expect(report.failures.map(\.reason) == [.noResponse])
            #expect(world.deleted.ids == [good.identifier])
            await world.cleanUp([good, bad, goodNew, badNew])
        }
    }
}

// MARK: 8 · what the screen does

struct MigrationFlowTests {
    static func failure(_ key: String, _ reason: MigrationFailure.Reason) -> MigrationFailure {
        .init(
            series: .init(sourceKey: "vieja", key: key, title: "Serie \(key)"),
            destination: .init(sourceKey: "nueva", key: key, title: "Destino \(key)"),
            sourceName: "Olympus",
            reason: reason
        )
    }

    static let short = MigrationFailure.Reason.shortfall(.init(kind: .endsBefore, reaches: 290, current: 300))

    private func ids(_ keys: String...) -> Set<MangaIdentifier> { Set(keys.map { .init(sourceKey: "vieja", mangaKey: $0) }) }

    private func notice(
        _ reasons: [MigrationFailure.Reason], _ mode: MigrationMode, _ policy: MigrationShortfallPolicy = .ask, asked: Bool = false
    ) -> MigrationNotice? {
        let report = MigrationReport(failures: reasons.enumerated().map { Self.failure("\($0.offset + 1)", $0.element) })
        guard case let .notice(notice) = MigrationFlow.next(report: report, mode: mode, policy: policy, asked: asked) else { return nil }
        return notice
    }

    @Test(arguments: [MigrationMode.single, .several, .forced])
    func withoutFailuresItCloses(mode: MigrationMode) {
        #expect(MigrationFlow.next(report: .init(), mode: mode, policy: .ask, asked: false) == .close)
        // and with one it never closes by itself
        #expect(notice([.noResponse], mode) != nil)
    }

    @Test func oneEntryStaysOpenWithItsReason() {
        for reason in [MigrationFailure.Reason.noResponse, .noChapters] {
            let shown = notice([reason], .single)
            #expect(shown?.title == NSLocalizedString("MIGRATION_NOT_DONE"))
            #expect(shown?.message == String(format: NSLocalizedString("MIGRATION_NO_CHAPTERS_%@_%@"), "Destino 1", "Olympus"))
            #expect(shown?.message.contains("Destino 1") == true && shown?.message.contains("Olympus") == true)
            #expect(shown?.actions == [.accept])
        }
        #expect(notice([.notSaved], .single)?.message == NSLocalizedString("MIGRATION_NOT_SAVED"))
        let report = MigrationReport(failures: [Self.failure("1", .noResponse)])
        #expect(MigrationFlow.next(after: .accept, report: report, mode: .single) == .stay)
    }

    @Test func severalSayWhichOnesAndThenClose() {
        let shown = notice([.noResponse, .noChapters, .notSaved], .several)
        #expect(shown?.title == String(format: NSLocalizedString("MIGRATION_NOT_DONE_%i"), 3))
        for title in ["Serie 1", "Serie 2", "Serie 3"] {
            #expect(shown?.message.contains(title) == true)
        }
        #expect(shown?.actions == [.accept])
        #expect(notice([.noResponse], .several)?.title == NSLocalizedString("MIGRATION_NOT_DONE_ONE"))
        #expect(MigrationFlow.next(after: .accept, report: .init(failures: [Self.failure("1", .noResponse)]), mode: .several) == .close)
        // a long list is cut, and says how many are left
        let many = notice(Array(repeating: .noResponse, count: 12), .several)
        #expect(many?.message.contains(String(format: NSLocalizedString("MIGRATION_AND_%i_MORE"), 4)) == true)
    }

    @Test func theForcedOneOffersAWayOut() {
        #expect(notice([.noResponse], .forced)?.actions == [.retry, .exit])
        let report = MigrationReport(failures: [Self.failure("1", .noResponse), Self.failure("2", .notSaved)])
        #expect(MigrationFlow.next(after: .retry, report: report, mode: .forced) == .run(ids("1", "2"), allowShortfall: false))
        #expect(MigrationFlow.next(after: .exit, report: report, mode: .forced) == .close)
        // every one falls short: there is a way out whatever the policy
        for policy in [MigrationShortfallPolicy.ask, .block] {
            #expect(notice([Self.short, Self.short], .forced, policy)?.actions.contains(.exit) == true)
        }
        #expect(notice([Self.short], .forced, .block)?.actions.contains(.migrateAnyway) == false)
        // nothing found for any: the way out is there from the start
        #expect(MigrationFlow.showsExit(mode: .forced, isLoading: false, matchedCount: 0, hasFailed: false))
        #expect(MigrationFlow.showsExit(mode: .forced, isLoading: false, matchedCount: 2, hasFailed: true))
        #expect(!MigrationFlow.showsExit(mode: .forced, isLoading: false, matchedCount: 2, hasFailed: false))
        #expect(!MigrationFlow.showsExit(mode: .several, isLoading: false, matchedCount: 0, hasFailed: true))
    }

    @Test func aDestinationThatFallsShortIsAskedOnce() {
        // one
        let one = notice([Self.short], .single)
        #expect(one?.title == NSLocalizedString("MIGRATION_ANYWAY_QUESTION"))
        #expect(one?.message == String(format: NSLocalizedString("MIGRATION_ENDS_BEFORE_%@_%@"), "290", "300"))
        #expect(one?.actions == [.migrateAnyway, .cancel])
        #expect(MigrationFlow.next(after: .cancel, report: .init(failures: [Self.failure("1", Self.short)]), mode: .single) == .stay)
        let blocked = notice([Self.short], .single, .block)
        #expect(blocked?.message == one?.message)
        #expect(blocked?.actions == [.accept])
        // several: only the ones that fall short, in one question, and the button is for all of them
        let report = MigrationReport(failures: [Self.failure("1", Self.short), Self.failure("2", .noResponse), Self.failure("3", Self.short)])
        let several = notice(report.failures.map(\.reason), .several)
        #expect(several?.actions == [.migrateAnyway, .cancel])
        #expect(several?.message.contains("Serie 1") == true && several?.message.contains("Serie 3") == true)
        #expect(several?.message.contains("Serie 2") == false)
        #expect(MigrationFlow.next(after: .migrateAnyway, report: report, mode: .several) == .run(ids("1", "3"), allowShortfall: true))
        // and then a single list with everything that was not migrated in the two rounds
        let final = MigrationFlow.next(after: .cancel, report: report, mode: .several)
        #expect(final == MigrationFlow.next(report: report, mode: .several, policy: .ask, asked: true))
        #expect(notice(report.failures.map(\.reason), .several, asked: true)?.actions == [.accept])
        #expect(notice(report.failures.map(\.reason), .several, asked: true)?.message.contains("Serie 2") == true)
        #expect(notice([Self.short], .several, .block)?.actions == [.accept])
        // forced: cancelling leaves the screen open if there is nothing else to say
        #expect(notice([Self.short], .forced)?.actions == [.migrateAnyway, .cancel, .exit])
        #expect(MigrationFlow.next(after: .cancel, report: .init(failures: [Self.failure("1", Self.short)]), mode: .forced) == .stay)
    }

    @Test func theSecondRoundReplacesTheFailuresItTried() {
        let first = MigrationReport(failures: [Self.failure("1", Self.short), Self.failure("2", .noResponse)])
        let second = MigrationReport(failures: [Self.failure("1", .noChapters)])
        let both = first.merging(second, of: ids("1"))
        #expect(both.failures.map(\.series.key).sorted() == ["1", "2"])
        #expect(both.failures.first { $0.series.key == "1" }?.reason == .noChapters)
    }

    @Test(arguments: ["es", "en"])
    func everyTextIsThere(language: String) throws {
        let bundle = try #require(Bundle(path: Bundle.main.path(forResource: language, ofType: "lproj") ?? ""))
        for key in [
            "MIGRATION_NOT_DONE", "MIGRATION_NOT_DONE_ONE", "MIGRATION_NOT_DONE_%i", "MIGRATION_NO_CHAPTERS_%@_%@", "MIGRATION_NOT_SAVED",
            "MIGRATION_UNTOUCHED_ONE", "MIGRATION_UNTOUCHED_MANY", "MIGRATION_LINE_NO_RESPONSE_%@", "MIGRATION_LINE_NO_CHAPTERS_%@",
            "MIGRATION_LINE_NOT_SAVED", "MIGRATION_AND_ONE_MORE", "MIGRATION_AND_%i_MORE", "MIGRATION_ANYWAY_QUESTION", "MIGRATION_ANYWAY",
            "MIGRATION_EXIT", "MIGRATION_ENDS_BEFORE_%@_%@", "MIGRATION_MISSING_CHAPTER_%@", "MIGRATION_MISSING_VOLUME_%@", "MIGRATION_NO_MATCH"
        ] {
            #expect(bundle.localizedString(forKey: key, value: "·", table: nil) != "·", "\(language): \(key)")
        }
    }
}

/// The screen itself, mounted.
@MainActor @Suite(.serialized, .ownWindow) struct MigrationScreenTests {
    private func presented(_ view: some View) async throws -> (window: UIWindow, screen: UIViewController, previous: UIWindow?) {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        let screen = SwiftUINavigationViewController(rootView: view)
        await withCheckedContinuation { done in root.present(screen, animated: false) { done.resume() } }
        return (window, screen, previous)
    }

    private func close(_ window: UIWindow, _ previous: UIWindow?) async {
        window.rootViewController?.dismiss(animated: false)
        window.isHidden = true
        previous?.makeKeyAndVisible()
    }

    @Test func oneSeriesThatDidNotAnswerLeavesTheScreenOpenWithTheNotice() async throws {
        let failure = MigrationFlowTests.failure("1", .noResponse)
        let runner = MigrationRunner(mode: .single, policy: .ask) { _, _ in .init(failures: [failure]) }
        let (window, screen, previous) = try await presented(
            MigrateSingleSearchView(targetSources: [], selectedSeries: failure.series, runner: runner)
        )
        runner.start(.init(options: .init(), fromSeries: [failure.series], toSeries: [failure.series.identifier: failure.destination]))
        let title = NSLocalizedString("MIGRATION_NOT_DONE")
        let shown = try await eventually(timeout: .seconds(10)) {
            (screen.presentedViewController as? UIAlertController)?.title == title
        }
        #expect(shown, "no notice over the screen")
        #expect(window.rootViewController?.presentedViewController === screen) // still open
        runner.choose(.accept)
        let gone = try await eventually(timeout: .seconds(10)) { screen.presentedViewController == nil }
        #expect(gone)
        #expect(window.rootViewController?.presentedViewController === screen)
        await close(window, previous)
    }

    /// SUWA-53 R1, C9: the forced screen stays open, with only what is left to migrate.
    @Test func theOnesMigratedLeaveTheListOfTheForcedScreen() async throws {
        let (done, down) = (MigrationFlowTests.failure("1", .noResponse), MigrationFlowTests.failure("2", .noResponse))
        let runner = MigrationRunner(mode: .forced, policy: .ask) { _, _ in
            .init(migrated: [.init(from: done.series, to: done.destination)], failures: [down])
        }
        let (window, screen, previous) = try await presented(
            MigrateResultsView(targetSources: [], selectedSeries: [done.series, down.series], forceMigrate: true, runner: runner)
        )
        func list(_ view: UIView) -> UICollectionView? { (view as? UICollectionView) ?? view.subviews.lazy.compactMap(list).first }
        func rows() -> Int { list(screen.view)?.numberOfItems(inSection: 0) ?? -1 }
        #expect(try await eventually { rows() == 2 }, "\(rows()) rows")
        runner.start(.init(
            options: .init(), fromSeries: [done.series, down.series],
            toSeries: [done.series.identifier: done.destination, down.series.identifier: down.destination]
        ))
        #expect(try await eventually { runner.notice?.actions == [.retry, .exit] })
        #expect(try await eventually { rows() == 1 }, "\(rows()) rows")
        #expect(window.rootViewController?.presentedViewController === screen)
        await close(window, previous)
    }

    /// The whole way of the forced one: ask, migrate anyway only what falls short, retry the rest, and out.
    @Test func theForcedScreenAsksRetriesAndExits() async throws {
        let short = MigrationFlowTests.failure("1", MigrationFlowTests.short)
        let down = MigrationFlowTests.failure("2", .noResponse)
        var rounds: [(ids: [String], allowShortfall: Bool)] = []
        let runner = MigrationRunner(mode: .forced, policy: .ask) { request, _ in
            rounds.append((request.fromSeries.map(\.key), request.allowShortfall))
            var report = MigrationReport()
            for series in request.fromSeries {
                if series.key == "1", request.allowShortfall {
                    report.migrated.append(.init(from: series, to: short.destination))
                } else {
                    report.failures.append(series.key == "1" ? short : down)
                }
            }
            return report
        }
        let (window, _, previous) = try await presented(EmptyView())
        var closed = false
        var migrated: [String] = []
        runner.onClose = { closed = true }
        runner.onMigrated = { migrated += $0.map(\.key) }
        runner.start(.init(
            options: .init(), fromSeries: [short.series, down.series],
            toSeries: [short.series.identifier: short.destination, down.series.identifier: down.destination]
        ))
        #expect(try await eventually(timeout: .seconds(10)) { runner.notice?.actions == [.migrateAnyway, .cancel, .exit] })
        runner.choose(.migrateAnyway)
        #expect(try await eventually(timeout: .seconds(10)) { runner.notice?.actions == [.retry, .exit] })
        #expect(rounds.map(\.ids) == [["1", "2"], ["1"]])
        #expect(rounds.map(\.allowShortfall) == [false, true])
        #expect(migrated == ["1"])
        #expect(!closed && runner.hasFailed)
        runner.choose(.exit)
        #expect(try await eventually(timeout: .seconds(10)) { closed })
        await close(window, previous)
    }
}
