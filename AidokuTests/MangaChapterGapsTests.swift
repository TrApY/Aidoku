//
//  MangaChapterGapsTests.swift
//  AidokuTests
//
//  SUWA-51 D24, D25: the page of a series says how many chapters it lacks, and between which ones.
//

import AidokuRunner
import CoreData
import Foundation
import Testing
import SwiftUI
import UIKit

@testable import Aidoku

struct ChapterListRowTests {
    private func rows(_ numbers: [Float?], all: [Float?]? = nil, sort: ChapterSortOption = .sourceOrder, filters: [ChapterFilterOption] = []) -> [String] {
        ChapterListRow.rows(
            numbers.enumerated().map { .init(key: "k\($0)", chapterNumber: $1) },
            catalog: .init(all ?? numbers),
            showsGaps: ChapterListRow.showsGaps(sort: sort, filters: filters)
        ).map {
            switch $0.content {
                case let .chapter(chapter, index): "\(index):\(chapter.chapterNumber.map { "\($0)" } ?? "-")"
                case let .gap(gap): "\(gap.ranges.map { "\($0.lowerBound)-\($0.upperBound)" })"
            }
        }
    }

    @Test(arguments: [ChapterSortOption.sourceOrder, .chapter])
    func betweenItsTwoNeighbours(sort: ChapterSortOption) {
        #expect(rows([376, 368, 367], sort: sort) == ["0:376.0", "[\"369-375\"]", "1:368.0", "2:367.0"])
        #expect(rows([367, 368, 376], sort: sort) == ["0:367.0", "1:368.0", "[\"369-375\"]", "2:376.0"])
        // one without number in the middle; and the same chapter of two scans
        #expect(rows([26, nil, 24], sort: sort) == ["0:26.0", "1:-", "[\"25-25\"]", "2:24.0"])
        #expect(rows([26, 24, 26, 24], sort: sort) == ["0:26.0", "[\"25-25\"]", "1:24.0", "2:26.0", "3:24.0"])
        #expect(rows([10, 12, 11, 13], sort: sort) == ["0:10.0", "1:12.0", "2:11.0", "3:13.0"])
        // what a filter of scan hides does not lack
        #expect(rows([4, 1], all: [4, 3, 2, 1], sort: sort) == ["0:4.0", "1:1.0"])
        #expect(rows([]) == [])
    }

    @Test func onlyWhereTheOrderIsByNumberAndTheListIsWhole() {
        #expect(rows([5, 1], sort: .uploadDate) == ["0:5.0", "1:1.0"])
        for type in ChapterFilterMethod.allCases {
            #expect(rows([5, 1], filters: [.init(type: type, exclude: false)]) == ["0:5.0", "1:1.0"])
        }
        #expect(rows([5, 1]).count == 3)
    }

    @Test func theHeader() {
        let chapters = String(format: NSLocalizedString("%i_CHAPTERS"), 379).lowercased()
        func missing(_ count: Int) -> String { String(format: NSLocalizedString("MISSING_%i"), count).lowercased() }
        #expect(ChapterListHeaderView.title(chapterCount: 379, missingCount: 8) == "\(chapters) · \(missing(8))")
        #expect(ChapterListHeaderView.title(chapterCount: 379, missingCount: 1) == "\(chapters) · \(NSLocalizedString("MISSING_ONE").lowercased())")
        #expect(ChapterListHeaderView.title(chapterCount: 379, missingCount: 0) == chapters)
        #expect(ChapterListHeaderView.title(chapterCount: nil, missingCount: 0) == NSLocalizedString("LOADING_ELLIPSIS"))
    }
}

@MainActor
@Suite(.serialized) struct MangaChapterGapsTests {
    private func source(_ numbers: [Float], scanlators: [String] = ["A"]) -> AidokuRunner.Source {
        MigrationTestRunner.source("s51.ficha") { _ in
            numbers.enumerated().map { .init(key: "c\($1)", chapterNumber: $1, scanlators: [scanlators[$0 % scanlators.count]], url: nil) }
        }
    }

    private func manga() -> AidokuRunner.Manga { .init(sourceKey: "s51.ficha", key: UUID().uuidString, title: "Ficha") }

    private func kinds(_ model: MangaView.ViewModel) -> [Bool] {
        model.rows.map { if case .gap = $0.content { true } else { false } }
    }

    @Test func theModelOfThePage() async {
        // the order chosen here is the one the next pages would start with
        let lastSort = UserDefaults.standard.object(forKey: ChapterSortMemory.defaultKey)
        defer { UserDefaults.standard.set(lastSort, forKey: ChapterSortMemory.defaultKey) }
        let model = MangaView.ViewModel(source: source([6, 5, 2, 1], scanlators: ["A", "B"]), manga: manga())
        await model.fetchData()
        #expect(model.catalog.missingCount == 2)
        #expect(kinds(model) == [false, false, true, false, false])
        #expect(model.listedChapters.map(\.key) == ["c6.0", "c5.0", "c2.0", "c1.0"]) // «Select all», «Mark all»
        model.chapterSortAscending = true
        #expect(kinds(model) == [false, false, true, false, false])
        model.chapterSortOption = .uploadDate
        #expect(!kinds(model).contains(true))
        model.chapterSortOption = .chapter
        #expect(kinds(model).contains(true))
        // no filter changes how many lack
        model.chapterFilters = [.init(type: .unread, exclude: true)]
        #expect(model.chapters.isEmpty)
        #expect(model.catalog.missingCount == 2)
        model.chapterFilters = []
        model.chapterScanlatorFilter = ["A"]
        #expect(model.chapters.count == 2)
        #expect(model.catalog.missingCount == 2)
        // downloaded, and no longer in the source: it does not lack
        model.otherDownloadedChapters = [.init(key: "viejo", chapterNumber: 3)]
        #expect(model.catalog.missingCount == 1)
    }

    /// SUWA-51 R1, C7: out of the library, with chapters 1 and 5 downloaded and a source that doesn't answer.
    @Test func withoutTheListOfTheSourceNothingLacks() async {
        let failing = MigrationTestRunner.source("s51.ficha") { _ in throw URLError(.cannotConnectToHost) }
        let model = MangaView.ViewModel(source: failing, manga: manga())
        let downloaded: [AidokuRunner.Chapter] = [.init(key: "d5", chapterNumber: 5), .init(key: "d1", chapterNumber: 1)]
        model.otherDownloadedChapters = downloaded
        #expect(model.catalog.missingCount == 0) // still loading
        await model.fetchData()
        #expect(model.error != nil)
        model.otherDownloadedChapters = downloaded
        #expect(model.catalog.missingCount == 0)
        #expect(model.readerCatalog == nil)
        // with it, the two count
        model.manga.chapters = [.init(key: "c6", chapterNumber: 6)]
        #expect(model.catalog.missingCount == 3)
        #expect(model.readerCatalog == model.catalog)
    }

    /// SUWA-51 R1, C9: tapping the chapter after a gap opens that chapter, with the numbers of the whole series: with
    /// «unread» on, the read ones are hidden, not missing.
    @Test(.ownWindow, arguments: [false, true]) func tappingTheChapterAfterTheGapOpensIt(unread: Bool) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let numbers: [Float] = [10, 7, 6, 5, 4, 3, 2, 1]
        let manga = manga()
        let id = manga.identifier
        // stored but out of the library: the reader can only get the numbers from the page
        await CoreDataManager.shared.container.performBackgroundTask { context in
            let object = CoreDataManager.shared.createManga(manga, context: context)
            object.chapterFlags = Int16(ChapterSortMemory.flags(.initial, into: unread ? ChapterFlagMask.unreadFilterEnabled : 0))
            CoreDataManager.shared.setCompleted(
                chapterIds: [4, 5, 6].map { .init(sourceKey: id.sourceKey, mangaKey: id.mangaKey, chapterKey: "c\(Float($0))") }, context: context
            )
            try? context.save()
        }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 1600)
        window.rootViewController = UINavigationController(rootViewController: MangaViewController(source: source(numbers), manga: manga, parent: nil))
        window.makeKeyAndVisible()
        func find<T: UIView>(_ view: UIView) -> T? { (view as? T) ?? view.subviews.lazy.compactMap { find($0) as T? }.first }
        func reader(_ controller: UIViewController?) -> ReaderViewController? {
            guard let controller else { return nil }
            return (controller as? ReaderViewController) ?? reader(controller.presentedViewController)
                ?? controller.children.lazy.compactMap(reader).first
        }
        // header, 10, «8 and 9 lack» (not with a filter), 7, 6...
        let row = unread ? 2 : 3
        var list: UICollectionView?
        #expect(try await eventually {
            list = find(window)
            return list?.numberOfItems(inSection: 0) == (unread ? 5 : 9) + 2
        }, "\(list?.numberOfItems(inSection: 0) ?? -1) rows")
        // what the list does with a tap on the row, until it opens: one that has just come in can miss it
        let tapped = try #require(list)
        try #require(try await eventually(every: .seconds(1)) {
            if reader(window.rootViewController) != nil { return true }
            tapped.delegate?.collectionView?(tapped, performPrimaryActionForItemAt: .init(item: row, section: 0))
            return false
        })
        let opened = try #require(reader(window.rootViewController))
        #expect(opened.chapter.key == "c7.0")
        #expect(opened.catalog == .init(numbers))
        func chapter(_ number: Float) -> AidokuRunner.Chapter { .init(key: "c\(number)", chapterNumber: number) }
        #expect(opened.chapterNotice(from: chapter(7), to: chapter(10)) == .missing(.init(ranges: [8...9])))
        #expect(opened.chapterNotice(from: chapter(3), to: chapter(7)) == (unread ? .hidden(3) : nil))
        await withCheckedContinuation { done in window.rootViewController?.dismiss(animated: false) { done.resume() } }
        window.isHidden = true
        previous?.makeKeyAndVisible()
        await DataRepositories.shared.history.removeAll(of: id)
        await DataRepositories.shared.library.remove(id)
    }

    /// SUWA-51 R2, G3: with a source that doesn't answer, a downloaded chapter opens without the numbers of the series, for
    /// the reader to look at what is stored. An empty list would be «nothing lacks».
    @Test(.ownWindow) func aDownloadOpensWithoutNumbersIfTheSourceDoesNotAnswer() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let failing = MigrationTestRunner.source("s51.ficha") { _ in throw URLError(.cannotConnectToHost) }
        let manga = manga()
        let cache = DownloadCache()
        cache.directory(for: ChapterIdentifier(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: "d1")).createDirectory()
        defer { try? FileManager.default.removeItem(at: cache.directory(for: manga.identifier)) }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 1600)
        window.rootViewController = UINavigationController(rootViewController: MangaViewController(source: failing, manga: manga, parent: nil))
        window.makeKeyAndVisible()
        func find<T: UIView>(_ view: UIView) -> T? { (view as? T) ?? view.subviews.lazy.compactMap { find($0) as T? }.first }
        func reader(_ controller: UIViewController?) -> ReaderViewController? {
            guard let controller else { return nil }
            return (controller as? ReaderViewController) ?? reader(controller.presentedViewController)
                ?? controller.children.lazy.compactMap(reader).first
        }
        // header, error, «downloaded», the chapter, end
        var list: UICollectionView?
        #expect(try await eventually {
            list = find(window)
            return list?.numberOfItems(inSection: 0) == 5
        }, "\(list?.numberOfItems(inSection: 0) ?? -1) rows")
        let tapped = try #require(list)
        try #require(try await eventually(every: .seconds(1)) {
            if reader(window.rootViewController) != nil { return true }
            tapped.delegate?.collectionView?(tapped, performPrimaryActionForItemAt: .init(item: 3, section: 0))
            return false
        })
        let opened = try #require(reader(window.rootViewController))
        #expect(opened.chapter.key == "d1")
        #expect(opened.catalog == nil)
        await withCheckedContinuation { done in window.rootViewController?.dismiss(animated: false) { done.resume() } }
        window.isHidden = true
        previous?.makeKeyAndVisible()
    }

    /// The page itself: a row more between the two, that is not selected.
    @Test(.ownWindow) func theRowOnThePage() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        func list(_ numbers: [Float]) async throws -> (UIWindow, UICollectionView) {
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 402, height: 1600)
            window.rootViewController = UINavigationController(
                rootViewController: MangaViewController(source: source(numbers), manga: manga(), parent: nil)
            )
            window.makeKeyAndVisible()
            func find(_ view: UIView) -> UICollectionView? {
                (view as? UICollectionView) ?? view.subviews.lazy.compactMap(find).first
            }
            // the header, the chapters and the end of the list
            var list: UICollectionView?
            _ = try await eventually {
                list = find(window)
                return (list?.numberOfItems(inSection: 0) ?? 0) >= numbers.count + 2
            }
            return (window, try #require(list))
        }
        let (whole, all) = try await list([4, 3, 2, 1])
        #expect(all.numberOfItems(inSection: 0) == 6)
        let (window, some) = try await list([6, 5, 2, 1])
        #expect(try await eventually { some.numberOfItems(inSection: 0) == 7 })
        // header, 6, 5, «3 and 4 lack», 2, 1, end
        some.allowsMultipleSelection = true
        let selectable = (1...5).map { some.delegate?.collectionView?(some, shouldSelectItemAt: .init(item: $0, section: 0)) }
        #expect(selectable == [true, true, false, true, true])
        let height = { some.layoutAttributesForItem(at: .init(item: $0, section: 0))?.frame.height ?? 0 }
        #expect(height(3) > 10 && height(3) < height(2))
        for window in [whole, window] { window.isHidden = true }
        previous?.makeKeyAndVisible()
    }
}
