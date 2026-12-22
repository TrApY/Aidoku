//
//  ChapterRewriteTests.swift
//  AidokuTests
//
//  SUWA-49 A5: a refresh writes only the chapters that changed (each one written goes up to iCloud).
//

import AidokuRunner
import CoreData
import Foundation
import Testing

@testable import Aidoku

/// The chapters of a manga that every save of the store writes.
private final class SavedChapters: @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [String] = []
    private var observer: NSObjectProtocol?

    init(of manga: MangaIdentifier) {
        observer = NotificationCenter.default.addObserver(forName: .NSManagedObjectContextDidSave, object: nil, queue: nil) { [weak self] note in
            let written = [NSInsertedObjectsKey, NSUpdatedObjectsKey].flatMap { (note.userInfo?[$0] as? Set<NSManagedObject>) ?? [] }
            let keys = written.compactMap { $0 as? ChapterObject }.filter { $0.mangaId == manga.mangaKey }.map(\.id)
            self?.lock.withLock { self?.keys += keys }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    /// The ones written since the last time it was asked.
    func take() -> [String] {
        lock.withLock {
            defer { keys = [] }
            return keys.sorted()
        }
    }
}

@Suite(.serialized) struct ChapterRewriteTests {
    private let id = MangaIdentifier(sourceKey: "contract.source", mangaKey: "a5-\(UUID().uuidString)")

    private func chapters(volume: Float? = nil) -> [AidokuRunner.Chapter] {
        (1...4).map {
            .init(
                key: "c\($0)", title: "Capítulo \($0)", chapterNumber: Float($0), volumeNumber: volume,
                dateUploaded: Date(timeIntervalSince1970: Double($0) * 86_400), scanlators: ["Olympus"],
                url: URL(string: "https://example.invalid/\($0)"), language: "es"
            )
        }
    }

    private func manga(_ chapters: [AidokuRunner.Chapter]) -> AidokuRunner.Manga {
        .init(sourceKey: id.sourceKey, key: id.mangaKey, title: "A5", chapters: chapters)
    }

    @Test func onlyWhatChangedIsWritten() async throws {
        let store = try await CoreDataFixture().make()
        let library = store.repos.library
        let saved = SavedChapters(of: id)
        await library.add(manga(chapters()), chapters: chapters(), defaultCategory: nil, adoptChapterFlags: nil)
        #expect(saved.take() == ["c1", "c2", "c3", "c4"])

        _ = await library.refresh(id, with: manga(chapters()), updateMetadata: false)
        #expect(saved.take() == [])

        var changed = chapters()
        changed[2].title = "Otro título"
        _ = await library.refresh(id, with: manga(changed), updateMetadata: false)
        #expect(saved.take() == ["c3"])
        #expect(await store.repos.chapters.chapters(of: id).map(\.title) == changed.map(\.title))
        await store.tearDown()
    }

    /// The -1 the model gives a chapter without volume is the same as none (SUWA-37).
    @Test func aVolumeOfMinusOneIsNoVolume() async throws {
        let store = try await CoreDataFixture().make()
        let library = store.repos.library
        await library.add(manga(chapters()), chapters: chapters(volume: -1), defaultCategory: nil, adoptChapterFlags: nil)
        let saved = SavedChapters(of: id)
        _ = await library.refresh(id, with: manga(chapters()), updateMetadata: false)
        #expect(saved.take() == [])
        // and a volume of its own is written
        _ = await library.refresh(id, with: manga(chapters(volume: 2)), updateMetadata: false)
        #expect(saved.take() == ["c1", "c2", "c3", "c4"])
        await store.tearDown()
    }

    @Test func theSameChapterTwiceInTheSourceIsStoredOnce() async throws {
        let store = try await CoreDataFixture().make()
        let twice = chapters() + chapters()
        await store.repos.library.add(manga(twice), chapters: twice, defaultCategory: nil, adoptChapterFlags: nil)
        #expect(await store.repos.chapters.chapters(of: id).map(\.key) == ["c1", "c2", "c3", "c4"])
        let outcome = await store.repos.library.refresh(id, with: manga(twice), updateMetadata: false)
        #expect(outcome?.newChapterCount == 0)
        await store.tearDown()
    }

    /// Every field `load` writes makes `needsLoad` say yes, one at a time.
    @Test func eachFieldCounts() async throws {
        let store = try CoreDataFixture.container()
        let id = id
        let base = chapters()[0]
        await store.container.performBackgroundTask { context in
            let object = ChapterObject(context: context)
            object.load(from: base, mangaId: id, sourceOrder: 3)
            #expect(!object.needsLoad(from: base, mangaId: id, sourceOrder: 3))
            #expect(!object.needsLoad(from: base, mangaId: id))

            func with(_ change: (inout AidokuRunner.Chapter) -> Void) -> AidokuRunner.Chapter {
                var chapter = base
                change(&chapter)
                return chapter
            }
            let changes: [(String, AidokuRunner.Chapter)] = [
                ("key", with { $0.key = "x" }), ("title", with { $0.title = "x" }), ("no title", with { $0.title = nil }),
                ("scanlators", with { $0.scanlators = ["Olympus", "Otro"] }), ("no scanlators", with { $0.scanlators = [] }),
                ("url", with { $0.url = nil }), ("language", with { $0.language = "en" }), ("no language", with { $0.language = nil }),
                ("chapter", with { $0.chapterNumber = 1.5 }), ("no chapter", with { $0.chapterNumber = nil }),
                ("volume", with { $0.volumeNumber = 2 }), ("date", with { $0.dateUploaded = nil }),
                ("thumbnail", with { $0.thumbnail = "x" }), ("locked", with { $0.locked = true })
            ]
            for (name, chapter) in changes {
                #expect(object.needsLoad(from: chapter, mangaId: id, sourceOrder: 3), "\(name)")
            }
            #expect(object.needsLoad(from: base, mangaId: id, sourceOrder: 4))
            #expect(object.needsLoad(from: base, mangaId: .init(sourceKey: "otra", mangaKey: id.mangaKey), sourceOrder: 3))
            #expect(object.needsLoad(from: base, mangaId: .init(sourceKey: id.sourceKey, mangaKey: "otra"), sourceOrder: 3))
            context.rollback()
        }
        CoreDataFixture.remove(store.container, directory: store.directory)
    }
}
