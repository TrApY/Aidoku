//
//  MigrationOrderTests.swift
//  AidokuTests
//
//  SUWA-53 M4-M8: the steps of a migration around its transaction. The settings go only once it is saved, the old
//  manga leaves the server library only once the new one is confirmed in it, two manga with the same key in two
//  sources are not mixed up, and the new entry is always in the library, with a single object per manga.
//

import AidokuRunner
import CoreData
import Foundation
import Testing

@testable import Aidoku

/// In the suite of the other migrations on the app's store: they share its categories, and removing one renumbers the
/// others (a migration running at that moment could not be saved).
extension MigrationEffectsTests {
    @Suite(.serialized) struct MigrationOrderTests {
        let world = MigrationWorld()
        private var old: AidokuRunner.Manga { world.manga("vieja", "1") }
        private var new: AidokuRunner.Manga { world.manga("nueva", "2") }
        private let newChapters = MigrationWorld.chapters("n", 1...4)

        /// Objects stored for a manga: how many manga, how many library entries.
        private func objects(_ id: MangaIdentifier) async -> [Int] {
            await CoreDataManager.shared.container.performBackgroundTask { context in
                let manga = MangaObject.fetchRequest()
                manga.predicate = NSPredicate(format: "sourceId == %@ AND id == %@", id.sourceKey, id.mangaKey)
                let library = LibraryMangaObject.fetchRequest()
                library.predicate = NSPredicate(format: "manga.sourceId == %@ AND manga.id == %@", id.sourceKey, id.mangaKey)
                return [(try? context.count(for: manga)) ?? -1, (try? context.count(for: library)) ?? -1]
            }
        }

        private func environment(lookup: ConflictingLookup) -> MigrationEnvironment {
            var environment = world.environment([:])
            environment.trackerLookup = { lookup.lookup($0) }
            return environment
        }

        // MARK: M4, M7

        @Test func aMigrationThatIsNotSavedLeavesTheSettingsInTheOriginal() async {
            await world.add(old)
            let conflict = ConflictingLookup(tracker: world.tracker, conflicting: old.identifier)
            var reasons: [MigrationFailure.Reason] = []
            let result = await MangaManager.migrate(
                options: .init(), from: old, to: new, withChapters: newChapters, environment: environment(lookup: conflict),
                onFailure: { reasons.append($0) }
            )
            #expect(conflict.fired)
            #expect(result == nil)
            #expect(reasons == [.notSaved])
            #expect(await world.state(old) == world.untouched(old)) // with its reading mode and its order
            #expect(UserDefaults.standard.object(forKey: "Reader.readingMode.\(new.identifier)") == nil)
            #expect(world.deleted.ids.isEmpty)
            await world.cleanUp([old, new])
        }

        @Test func keepingTheOriginalAMigrationThatIsNotSavedTakesTheNewOneOut() async {
            await world.add(old)
            let (oldId, sort) = (old.identifier, world.sort)
            // the order in the library flags makes the migration write in the new manga too
            await CoreDataManager.shared.container.performBackgroundTask { context in
                CoreDataManager.shared.getManga(mangaId: oldId, context: context)?.chapterFlags = Int16(ChapterSortMemory.flags(sort, into: 0))
                try? context.save()
            }
            let conflict = ConflictingLookup(tracker: world.tracker, conflicting: new.identifier)
            let result = await MangaManager.migrate(
                options: .init(keepOriginal: true), from: old, to: new, withChapters: newChapters, environment: environment(lookup: conflict)
            )
            #expect(conflict.fired)
            #expect(result == nil)
            #expect(await world.state(old) == world.untouched(old))
            #expect(await objects(new.identifier) == [0, 0])
            await world.cleanUp([old, new])
        }

        /// SUWA-53 R1, C3: the destination was stored out of the library, with things of its own.
        @Test func keepingTheOriginalAMigrationThatIsNotSavedLeavesAStoredDestinationAsItWas() async {
            await world.add(old)
            let (oldId, newId, sort) = (old.identifier, new.identifier, world.sort)
            await store(new)
            await CoreDataManager.shared.container.performBackgroundTask { context in
                CoreDataManager.shared.getManga(mangaId: oldId, context: context)?.chapterFlags = Int16(ChapterSortMemory.flags(sort, into: 0))
                CoreDataManager.shared.setChapters(MigrationWorld.chapters("n", 1...4), mangaId: newId, context: context)
                CoreDataManager.shared.setProgress(
                    7, chapterId: .init(sourceKey: newId.sourceKey, mangaKey: newId.mangaKey, chapterKey: "n3"), totalPages: 20, context: context
                )
                try? context.save()
            }
            await DataRepositories.shared.tracks.add(TrackItem(
                id: "propio", trackerId: "s53.otro", mangaId: newId, title: "Propio", chapterOffset: 0
            ))
            DownloadAheadSetting.set(3, for: newId)
            defer { DownloadAheadSetting.set(0, for: newId) }

            let conflict = ConflictingLookup(tracker: world.tracker, conflicting: newId)
            let result = await MangaManager.migrate(
                options: .init(keepOriginal: true), from: old, to: new, withChapters: newChapters, environment: environment(lookup: conflict)
            )
            #expect(conflict.fired)
            #expect(result == nil)
            #expect(await objects(newId) == [1, 0]) // stored, and out of the library
            #expect(await DataRepositories.shared.chapters.chapters(of: newId).map(\.key) == ["n4", "n3", "n2", "n1"])
            #expect(await world.state(new).history == ["n3": 7])
            #expect(await DataRepositories.shared.tracks.items(of: newId).map(\.id) == ["propio"])
            #expect(DownloadAheadSetting.get(for: newId) == 3)
            #expect(await world.state(old) == world.untouched(old))
            await DataRepositories.shared.tracks.remove(trackerId: "s53.otro", manga: newId)
            await world.cleanUp([old, new])
        }

        // MARK: Two originals with the same destination (SUWA-53 R1, C4)

        /// Holds the transaction that gets here first until another one gets here too, or for a second: with the two of
        /// them inside, neither sees the destination the other stores.
        private final class Meeting: @unchecked Sendable {
            private let lock = NSLock()
            private var arrived = 0
            private let another = DispatchSemaphore(value: 0)
            private(set) var met = false

            func arrive() {
                let isFirst = lock.withLock {
                    arrived += 1
                    return arrived == 1
                }
                if isFirst {
                    let found = another.wait(timeout: .now() + 1) == .success
                    lock.withLock { met = found }
                } else {
                    another.signal()
                }
            }
        }

        @Test(arguments: [false, true])
        func twoOriginalsWithTheSameDestinationLeaveOne(keepOriginal: Bool) async {
            let others = (1...3).map { world.manga("antigua\($0)", "\($0)") }
            let another = world.manga("nueva", "9")
            for manga in others { await world.add(manga) }
            let meeting = Meeting()
            var environment = world.environment(["nueva": { manga in MigrationWorld.chapters("n\(manga.key)-", 1...4) }])
            let tracker = world.tracker
            environment.trackerLookup = { id in
                meeting.arrive()
                return id == tracker.id ? tracker : nil
            }
            let report = await MangaManager.shared.migrate(
                options: .init(keepOriginal: keepOriginal), fromSeries: [others[0], others[1]],
                toSeries: [others[0].identifier: new, others[1].identifier: new],
                environment: environment
            )
            #expect(Set(report.migrated.map(\.from.identifier)) == Set(others[0...1].map(\.identifier)))
            #expect(report.failures.isEmpty)
            #expect(!meeting.met)
            #expect(await objects(new.identifier) == [1, 1])
            #expect(await world.state(new).history == ["n2-1": -1, "n2-2": 4])
            // with different ones they still go at once
            let atOnce = Meeting()
            environment.trackerLookup = { id in
                atOnce.arrive()
                return id == tracker.id ? tracker : nil
            }
            if !keepOriginal { await world.add(others[0]) }
            await MangaManager.shared.migrate(
                options: .init(keepOriginal: keepOriginal), fromSeries: [others[0], others[2]],
                toSeries: [others[0].identifier: new, others[2].identifier: another],
                environment: environment
            )
            #expect(atOnce.met)
            for _ in 0..<2 { await world.cleanUp(others + [new, another]) } // twice: a repeated one would stay behind
        }

        /// SUWA-53 R2, G3: the whole queue of a destination goes, not only the second one.
        @Test func threeOriginalsWithTheSameDestinationAreAllMigrated() async {
            let others = (1...3).map { world.manga("antigua\($0)", "\($0)") }
            for manga in others { await world.add(manga) }
            let report = await MangaManager.shared.migrate(
                options: .init(), fromSeries: others,
                toSeries: Dictionary(uniqueKeysWithValues: others.map { ($0.identifier, new) }),
                environment: world.environment(["nueva": { _ in MigrationWorld.chapters("n", 1...4) }])
            )
            #expect(Set(report.migrated.map(\.from.identifier)) == Set(others.map(\.identifier)))
            #expect(report.failures.isEmpty)
            #expect(await objects(new.identifier) == [1, 1])
            for manga in others { #expect(await objects(manga.identifier) == [0, 0]) }
            await world.cleanUp(others + [new])
        }

        // MARK: M5

        private let inLibrary = Data(#"{"data":{"manga":{"inLibrary":true}}}"#.utf8)
        private let notInLibrary = Data(#"{"data":{"manga":{"inLibrary":false}}}"#.utf8)

        /// What the server gets when `old` is replaced with `new` (both ids of the server).
        private func applyOnTheServer(
            old: MangaIdentifier, new: MangaIdentifier, newIsServer: Bool = true, marked: Bool = false, server: SuwayomiFakeServer
        ) async {
            for id in [old, new] {
                UserDefaults.standard.set("https://suwayomi.example:4567/", forKey: "\(id.sourceKey).server")
            }
            defer {
                for id in [old, new] { UserDefaults.standard.removeObject(forKey: "\(id.sourceKey).server") }
            }
            server.respond("RemoveFromServerLibrary", .success(Data(#"{"data":{"updateManga":{"manga":{"id":753,"inLibrary":false}}}}"#.utf8)))
            let tracker = SuwayomiTracker(api: SuwayomiApi(transport: server.transport))
            if marked { tracker.markedInLibrary.insert(SuwayomiMigrationPlan.trackId(for: new)) }
            let plan = SuwayomiMigrationPlan.make(old: old, new: new, oldIsServer: true, newIsServer: newIsServer, oldLeavesLibrary: true)
            await tracker.applyMigration(plan, old: old, new: new, highestChapterRead: nil)
        }

        private var oldOnServer: MangaIdentifier { .init(sourceKey: "\(world.key).a", mangaKey: "753") }
        private var newOnServer: MangaIdentifier { .init(sourceKey: "\(world.key).a", mangaKey: "897") }

        @Test func theOldOneStaysOnTheServerIfTheNewOneCouldNotBeAdded() async {
            let server = SuwayomiFakeServer()
            server.respond("GetInLibrary", .success(notInLibrary))
            server.respond("AddToServerLibrary", .failure(URLError(.timedOut)))
            await applyOnTheServer(old: oldOnServer, new: newOnServer, server: server)
            #expect(server.count("AddToServerLibrary") == 1)
            #expect(server.count("RemoveFromServerLibrary") < 1)
        }

        @Test(arguments: [false, true])
        func theOldOneStaysOnTheServerIfTheNewOneIsNotConfirmed(marked: Bool) async {
            let server = SuwayomiFakeServer()
            server.respond("GetInLibrary", .success(notInLibrary))
            server.respond("AddToServerLibrary", .success(Data(#"{"data":{"updateManga":{"manga":{"id":897,"inLibrary":true}}}}"#.utf8)))
            await applyOnTheServer(old: oldOnServer, new: newOnServer, marked: marked, server: server)
            #expect(server.count("RemoveFromServerLibrary") < 1)
            // tracking off for its connection: it is not added, and it still has to be there
            await applyOnTheServer(old: oldOnServer, new: newOnServer, newIsServer: false, server: server)
            #expect(server.count("RemoveFromServerLibrary") < 1)
            // confirmed: the old one goes
            server.respond("GetInLibrary", .success(inLibrary))
            await applyOnTheServer(old: oldOnServer, new: newOnServer, marked: marked, server: server)
            #expect(server.variables("RemoveFromServerLibrary").map { $0["id"] as? Int } == [753])
        }

        @Test func theSameMangaOfTheServerInTwoSourcesStaysInIt() async {
            let server = SuwayomiFakeServer()
            server.respond("GetInLibrary", .success(inLibrary))
            let other = MangaIdentifier(sourceKey: "\(world.key).b", mangaKey: "753")
            await applyOnTheServer(old: oldOnServer, new: other, server: server)
            #expect(server.count("RemoveFromServerLibrary") < 1)
        }

        @Test func aNewOneOfAnotherKindOfSourceHasNothingToConfirm() async {
            let server = SuwayomiFakeServer()
            await applyOnTheServer(old: oldOnServer, new: .init(sourceKey: "otra.s53", mangaKey: "753"), newIsServer: false, server: server)
            #expect(server.count("GetInLibrary") < 1)
            #expect(server.variables("RemoveFromServerLibrary").map { $0["id"] as? Int } == [753])
        }

        // MARK: M6

        @Test func twoMangaWithTheSameKeyEachGoToTheirOwn() async {
            let (one, two) = (world.manga("vieja", "1"), world.manga("antigua", "1"))
            let (newOne, newTwo) = (world.manga("nueva", "8"), world.manga("nueva", "9"))
            await world.add(one)
            await world.add(two)
            let report = await MangaManager.shared.migrate(
                options: .init(), fromSeries: [one, two],
                toSeries: [one.identifier: newOne, two.identifier: newTwo],
                environment: world.environment(["nueva": { manga in MigrationWorld.chapters("n\(manga.key)-", 1...4) }])
            )
            let went = Dictionary(uniqueKeysWithValues: report.migrated.map { ($0.from.identifier, $0.to.identifier) })
            #expect(went == [one.identifier: newOne.identifier, two.identifier: newTwo.identifier])
            #expect(await world.state(newOne).history == ["n8-1": -1, "n8-2": 4])
            #expect(await world.state(newTwo).history == ["n9-1": -1, "n9-2": 4])
            #expect(await objects(newOne.identifier) == [1, 1])
            #expect(await objects(newTwo.identifier) == [1, 1])
            await world.cleanUp([one, two, newOne, newTwo])
        }

        @Test func theSameKeyInAnotherSourceAlreadyInTheLibraryLeavesOne() async {
            let other = world.manga("nueva", "1")
            await world.add(old)
            await MangaManager.shared.addToLibrary(manga: other, chapters: newChapters, bindTrackers: false)
            let result = await MangaManager.migrate(
                options: .init(), from: old, to: other, withChapters: newChapters, environment: world.environment([:])
            )
            #expect(result != nil)
            #expect(await objects(other.identifier) == [1, 1])
            #expect(await objects(old.identifier) == [0, 0])
            await world.cleanUp([old, other])
            await world.cleanUp([old, other]) // twice: a repeated one would stay behind
        }

        // MARK: M8

        /// Stored, but not in the library (as a local file taken out of it, or a manga another device removed).
        private func store(_ manga: AidokuRunner.Manga) async {
            await CoreDataManager.shared.container.performBackgroundTask { context in
                CoreDataManager.shared.createManga(manga, context: context)
                try? context.save()
            }
        }

        @Test(arguments: [true, false], [false, true])
        func aStoredMangaOutOfTheLibraryEndsUpInIt(categories: Bool, keepOriginal: Bool) async throws {
            await world.add(old)
            await store(new)
            let (oldId, newId) = (old.identifier, new.identifier)
            let dates = [Date(timeIntervalSince1970: 1_700_000_000), Date(timeIntervalSince1970: 1_710_000_000), Date(timeIntervalSince1970: 1_720_000_000)]
            await CoreDataManager.shared.container.performBackgroundTask { context in
                let entry = CoreDataManager.shared.getLibraryManga(mangaId: oldId, context: context)
                entry?.dateAdded = dates[0]
                entry?.lastOpened = dates[1]
                entry?.lastRead = dates[2]
                try? context.save()
            }
            let result = await MangaManager.migrate(
                options: .init(categories: categories, keepOriginal: keepOriginal), from: old, to: new, withChapters: newChapters,
                environment: world.environment([:])
            )
            #expect(result != nil)
            #expect(await objects(newId) == [1, 1])
            #expect(await objects(oldId) == (keepOriginal ? [1, 1] : [0, 0]))
            let state = await world.state(new)
            #expect(state.inLibrary)
            #expect(state.categories == (categories ? [world.category] : []))
            #expect(state.history == ["n1": -1, "n2": 4])
            if !keepOriginal {
                let moved = await CoreDataManager.shared.container.performBackgroundTask { context -> [Date?] in
                    let entry = CoreDataManager.shared.getLibraryManga(mangaId: newId, context: context)
                    return [entry?.dateAdded, entry?.lastOpened, entry?.lastRead]
                }
                #expect(moved == dates)
            }
            await world.cleanUp([old, new])
        }

        /// «Migrar» can also be used from a manga that is not in the library.
        @Test func anOriginalOutOfTheLibraryLeavesTheNewOneInIt() async {
            let result = await MangaManager.migrate(
                options: .init(), from: old, to: new, withChapters: newChapters, environment: world.environment([:])
            )
            #expect(result != nil)
            #expect(await objects(new.identifier) == [1, 1])
            await world.cleanUp([old, new])
        }
    }
}
