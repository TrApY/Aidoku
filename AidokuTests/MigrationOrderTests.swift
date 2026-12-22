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
