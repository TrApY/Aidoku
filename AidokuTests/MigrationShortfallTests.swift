//
//  MigrationShortfallTests.swift
//  AidokuTests
//
//  SUWA-53 M9: a destination that doesn't reach where the user is. Which ones do, and what a migration does with them
//  under each policy (every test gives the policy: changing the default one breaks none).
//

import AidokuRunner
import CoreData
import Foundation
import Testing

@testable import Aidoku

struct MigrationShortfallRuleTests {
    private func read(_ numbers: ClosedRange<Int>) -> [MigrationHistory.Entry] {
        numbers.map { .init(chapter: Float($0), completed: true) }
    }

    private func half(_ number: Float, page: Int = 12) -> MigrationHistory.Entry {
        .init(chapter: number, completed: false, progress: page, total: 40)
    }

    private func chapters(_ numbers: [Float]) -> [AidokuRunner.Chapter] {
        numbers.map { .init(key: "c\($0)", chapterNumber: $0) }
    }

    private func chapters(_ range: ClosedRange<Int>) -> [AidokuRunner.Chapter] { chapters(range.map(Float.init)) }

    @Test func itEndsBefore() {
        let found = MigrationShortfall.check(old: read(1...299) + [half(300)], newChapters: chapters(1...290))
        #expect(found == .init(kind: .endsBefore, reaches: 290, current: 300))
        // by the highest number completed, not by the last one read
        let old = [MigrationHistory.Entry(chapter: 300, completed: true, dateRead: .distantPast), .init(chapter: 5, completed: true, dateRead: .now)]
        #expect(MigrationShortfall.check(old: old, newChapters: chapters(1...290)) == .init(kind: .endsBefore, reaches: 290, current: 300))
        #expect(MigrationShortfall.check(old: read(1...300), newChapters: chapters(1...300)) == nil)
    }

    @Test func aGapBelowDoesNotCount() {
        #expect(MigrationShortfall.check(old: read(1...300), newChapters: chapters([299, 301])) == nil)
        #expect(MigrationShortfall.check(old: read(1...301), newChapters: chapters([299])) != nil)
    }

    @Test func theUnfinishedChapterIsNotThere() {
        let there = (1...299).map(Float.init) + [301]
        #expect(MigrationShortfall.check(old: read(1...299) + [half(300)], newChapters: chapters(there))
            == .init(kind: .missingChapter, reaches: 301, current: 300))
        #expect(MigrationShortfall.check(old: read(1...299) + [half(300)], newChapters: chapters(1...300)) == nil)
        // one below what was read is taken as read
        #expect(MigrationShortfall.check(old: read(1...11) + read(13...200) + [half(12)], newChapters: chapters([1, 200])) == nil)
    }

    /// SUWA-53 R1, C2: by the same pairing the migration uses, which looks at the volume too.
    @Test func theUnfinishedChapterIsThereInAnotherVolume() {
        func inVolume(_ volume: Float?, _ number: Float = 300) -> MigrationHistory.Entry {
            .init(chapter: number, volume: volume, completed: false, progress: 12, total: 40)
        }
        func there(_ volume: Float?) -> [AidokuRunner.Chapter] {
            chapters(1...299) + [.init(key: "c300", chapterNumber: 300, volumeNumber: volume)]
        }
        let old = read(1...299) + [inVolume(30)]
        #expect(MigrationHistory.plan(old: old, newChapters: there(31)).inProgress.isEmpty) // its page would be lost
        #expect(MigrationShortfall.check(old: old, newChapters: there(31)) == .init(kind: .missingChapter, reaches: 300, current: 300))
        // the same volume, or one of the two without it: it is that one
        #expect(MigrationShortfall.check(old: old, newChapters: there(30)) == nil)
        #expect(MigrationShortfall.check(old: old, newChapters: there(nil)) == nil)
        #expect(MigrationShortfall.check(old: read(1...299) + [inVolume(nil)], newChapters: there(31)) == nil)
        // two of them, and only one is there
        #expect(MigrationShortfall.check(old: old + [inVolume(31)], newChapters: there(31))?.kind == .missingChapter)
        // two with that number that go to the same one: none is missing
        #expect(MigrationShortfall.check(old: old + [inVolume(nil)], newChapters: there(30)) == nil)
    }

    @Test func decimalsAreComparedByTheirWholePart() {
        let old = read(1...300) + [.init(chapter: 300.5, completed: true)]
        #expect(MigrationShortfall.check(old: old, newChapters: chapters(1...300)) == nil)
        #expect(MigrationShortfall.check(old: old, newChapters: chapters(1...299))?.current == 300.5)
    }

    @Test func nothingMatches() {
        #expect(MigrationShortfall.check(old: read(1...300), newChapters: chapters(500...600))?.kind == .noMatch)
        // without numbers
        let none: [AidokuRunner.Chapter] = (1...300).map { .init(key: "c\($0)", title: "Capítulo") }
        #expect(MigrationShortfall.check(old: read(1...300), newChapters: none)?.kind == .noMatch)
        #expect(MigrationShortfall.check(old: read(1...3), newChapters: chapters([-1, -1, -1, -1]))?.kind == .noMatch)
        // with volumes, but what was read has chapter numbers
        let volumes: [AidokuRunner.Chapter] = (1...12).map { .init(key: "v\($0)", volumeNumber: Float($0)) }
        #expect(MigrationShortfall.check(old: read(1...300), newChapters: volumes)?.kind == .noMatch)
        // what was read has no numbers at all
        #expect(MigrationShortfall.check(old: [.init(completed: true)], newChapters: chapters(1...10))?.kind == .noMatch)
    }

    @Test func byVolumes() {
        let old = (1...10).map { MigrationHistory.Entry(chapter: nil, volume: Float($0), completed: true) }
        func volumes(_ range: ClosedRange<Int>) -> [AidokuRunner.Chapter] { range.map { .init(key: "v\($0)", volumeNumber: Float($0)) } }
        #expect(MigrationShortfall.check(old: old, newChapters: volumes(1...5)) == .init(kind: .endsBefore, reaches: 5, current: 10, byVolume: true))
        #expect(MigrationShortfall.check(old: old, newChapters: volumes(1...12)) == nil)
    }

    @Test func withNothingReadThereIsNothingToLose() {
        #expect(MigrationShortfall.check(old: [], newChapters: chapters(1...2)) == nil)
        #expect(MigrationShortfall.check(old: [half(5, page: 0)], newChapters: chapters(1...2)) == nil)
        // and the same destination falls short as soon as something was
        #expect(MigrationShortfall.check(old: [half(5)], newChapters: chapters(1...2)) != nil)
    }
}

/// In the suite of the other migrations on the app's store: they share its categories, and removing one renumbers the
/// others (a migration running at that moment could not be saved).
extension MigrationEffectsTests {
    @Suite(.serialized) struct MigrationShortfallTests {
        let world = MigrationWorld()

        /// Read up to `done`, and the next one at page 12.
        private func add(_ manga: AidokuRunner.Manga, done: Int) async {
            let id = manga.identifier
            await MangaManager.shared.addToLibrary(manga: manga, chapters: MigrationWorld.chapters("o", 1...(done + 5)), bindTrackers: false)
            await CoreDataManager.shared.container.performBackgroundTask { context in
                func chapter(_ number: Int) -> ChapterIdentifier { .init(sourceKey: id.sourceKey, mangaKey: id.mangaKey, chapterKey: "o\(number)") }
                CoreDataManager.shared.setCompleted(chapterIds: (1...done).map(chapter), context: context)
                CoreDataManager.shared.setProgress(12, chapterId: chapter(done + 1), totalPages: 40, context: context)
                try? context.save()
            }
        }

        private func migrate(
            _ options: MigrationOptions = .init(), policy: MigrationShortfallPolicy, allowShortfall: Bool = false,
            _ pairs: [(AidokuRunner.Manga, AidokuRunner.Manga)]
        ) async -> MigrationReport {
            await MangaManager.shared.migrate(
                options: options, fromSeries: pairs.map(\.0),
                toSeries: Dictionary(uniqueKeysWithValues: pairs.map { ($0.0.identifier, $0.1) }),
                allowShortfall: allowShortfall,
                environment: world.environment(policy: policy, [
                    "corta": { _ in MigrationWorld.chapters("n", 1...29) },
                    "larga": { _ in MigrationWorld.chapters("n", 1...40) },
                    "caida": { _ in throw URLError(.timedOut) }
                ])
            )
        }

        private func history(_ manga: AidokuRunner.Manga) async -> [String: Int] {
            await DataRepositories.shared.history.readingHistory(of: manga.identifier).mapValues(\.page)
        }

        private let short = MigrationShortfall(kind: .endsBefore, reaches: 29, current: 31)

        @Test func askingLeavesItAsItWasUntilTheUserSaysSo() async {
            let (old, new) = (world.manga("vieja", "1"), world.manga("corta", "2"))
            await add(old, done: 30)
            let before = await history(old)
            #expect(before["o31"] == 12 && before.count == 31)
            for policy in [MigrationShortfallPolicy.ask, .block] {
                let report = await migrate(policy: policy, [(old, new)])
                #expect(report.failures.map(\.reason) == [.shortfall(short)])
                #expect(report.migrated.isEmpty)
                #expect(await history(old) == before)
                #expect(await DataRepositories.shared.library.contains(old.identifier))
                #expect(await !DataRepositories.shared.manga.contains(new.identifier))
            }
            #expect(world.deleted.ids.isEmpty)
            // never, even if asked to
            #expect(await migrate(policy: .block, allowShortfall: true, [(old, new)]).failures.count == 1)
            #expect(await history(old) == before)
            // the user said yes
            let report = await migrate(policy: .ask, allowShortfall: true, [(old, new)])
            #expect(report.migrated.count == 1 && report.failures.isEmpty)
            #expect(await history(new).count == 29)
            #expect(await !DataRepositories.shared.library.contains(old.identifier))
            await world.cleanUp([old, new])
        }

        /// The second round still refuses a destination that doesn't answer.
        @Test func allowingItDoesNotAllowADestinationThatIsDown() async {
            let (old, new) = (world.manga("vieja", "1"), world.manga("caida", "2"))
            await add(old, done: 30)
            #expect(await migrate(policy: .ask, allowShortfall: true, [(old, new)]).failures.map(\.reason) == [.noResponse])
            #expect(await history(old).count == 31)
            await world.cleanUp([old, new])
        }

        @Test func allowingAlwaysMigratesAsBefore() async {
            let (old, new) = (world.manga("vieja", "1"), world.manga("corta", "2"))
            await add(old, done: 30)
            #expect(await migrate(policy: .allow, [(old, new)]).migrated.count == 1)
            #expect(await history(new).count == 29)
            await world.cleanUp([old, new])
        }

        /// Keeping the original, or without the read chapters, no place is lost: nothing is asked.
        @Test func itOnlyMattersWhenTheReadingIsReplaced() async {
            let (old, new) = (world.manga("vieja", "1"), world.manga("corta", "2"))
            await add(old, done: 30)
            #expect(await migrate(.init(), policy: .ask, [(old, new)]).failures.count == 1)
            #expect(await migrate(.init(keepOriginal: true, deleteDownloads: false), policy: .ask, [(old, new)]).migrated.count == 1)
            #expect(await migrate(.init(readChapters: false), policy: .ask, [(old, new)]).migrated.count == 1)
            await world.cleanUp([old, new])
        }

        @Test func inALotTheOthersGoOn() async {
            let old = ["1", "2", "3"].map { world.manga("vieja", $0) }
            let new = [world.manga("larga", "4"), world.manga("corta", "5"), world.manga("larga", "6")]
            for manga in old { await add(manga, done: 30) }
            let report = await migrate(policy: .ask, Array(zip(old, new)))
            #expect(report.migrated.map(\.from.key).sorted() == ["1", "3"])
            #expect(report.failures.map(\.series.key) == ["2"])
            #expect(await history(old[1]).count == 31)
            #expect(await history(new[0])["n31"] == 12)
            await world.cleanUp(old + new)
        }

        /// It reads the numbers without the repairs `readingHistory` writes.
        @Test func theCheckWritesNothing() async throws {
            let store = try await CoreDataFixture().make()
            let id = MangaIdentifier(sourceKey: "s53.lectura", mangaKey: "1")
            let manga = AidokuRunner.Manga(sourceKey: id.sourceKey, key: id.mangaKey, title: "x")
            await store.repos.library.add(manga, chapters: MigrationWorld.chapters("o", 1...3), defaultCategory: nil, adoptChapterFlags: nil)
            let chapter = ChapterIdentifier(sourceKey: id.sourceKey, mangaKey: id.mangaKey, chapterKey: "o2")
            await store.seed.addHistory(HistorySeed(chapter: chapter, progress: 7, total: 20, linked: false))
            #expect(await store.repos.history.migrationEntries(of: id).map(\.progress) == [7])
            // still not linked to its chapter: reading it again gives no number
            #expect(await store.repos.history.migrationEntries(of: id).map(\.chapter) == [nil])
            await store.tearDown()
        }
    }
}
