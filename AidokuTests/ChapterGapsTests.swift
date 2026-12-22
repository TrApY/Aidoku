//
//  ChapterGapsTests.swift
//  AidokuTests
//
//  SUWA-51 D22, D23, D27: the rule of the chapters a series lacks, and what the pages between chapters say with it.
//

import AidokuRunner
import Foundation
import Testing
import UIKit

@testable import Aidoku

struct ChapterGapsTests {
    typealias Catalog = ChapterGaps.Catalog

    private func gap(_ from: Float?, _ to: Float?, _ numbers: [Float?]) -> [ClosedRange<Int>]? {
        Catalog(numbers).gap(from: from, to: to)?.ranges
    }

    /// The real numbers of «Subiendo de Nivel 10.000 años en el futuro» (22-dic): 379 chapters, 10 of them halves.
    static let leveling: [Float?] = (1...376).filter { $0 != 315 && !(369...375).contains($0) }.map { Float($0) }
        + [20.5, 57.5, 90.5, 120.5, 150.5, 200.5, 230.5, 260.5, 290.5, 300.5, 314.5]

    @Test func whatLacksBetweenTwo() {
        #expect(gap(41, 44, [40, 41, 44]) == [42...43])
        #expect(gap(44, 41, [40, 41, 44]) == [42...43])
        #expect(gap(314.5, 316, [314, 314.5, 316]) == [315...315])
        #expect(gap(368, 376, [368, 376]) == [369...375])
        #expect(gap(10, 10.5, [10, 10.5, 12]) == nil)
        #expect(gap(10, 10, [10, 12]) == nil)
        #expect(gap(-1, 1, [-1, 1, 3]) == nil)
        #expect(gap(nil, 5, [1, 5]) == nil)
        #expect(gap(50, 1, (1...50).map { Float($0) }) == nil)
        #expect(gap(10, 15, [10, 12, 15]) == [11...11, 13...14])
        #expect(gap(1, 5, []) == nil) // nothing known
    }

    @Test func aWholeSeries() {
        let list = Catalog(Self.leveling)
        #expect(Self.leveling.count == 379)
        #expect(list.missingCount == 8)
        #expect(zip(list.numbers, list.numbers.dropFirst()).compactMap { list.gap(from: Float($0), to: Float($1))?.ranges.first } == [315...315, 369...375])
        // not in order: nothing lacks; and what is before the first or after the last does not count
        #expect(Catalog([10, 12, 11, 13]).missingCount == 0)
        #expect(Catalog([nil, -1, nil]).missingCount == 0)
        #expect(gap(10, 12, [10, 12, 11, 13]) == nil)
        #expect(gap(10, 14, [10, 12, 11, 14]) == [13...13])
    }

    @Test func whatAFilterHidesDoesNotLack() {
        let catalog = Catalog((1...7).map { Float($0) })
        #expect(ChapterGaps.notice(from: 3, to: 7, catalog: catalog, listed: [1, 2, 3, 7]) == .hidden(3))
        // they are in the list, somewhere else
        #expect(ChapterGaps.notice(from: 3, to: 7, catalog: catalog, listed: [1, 2, 3, 7, 6, 5, 4]) == nil)
        #expect(ChapterGaps.notice(from: 3, to: 7, catalog: nil, listed: [3, 7]) == nil)
        // of both kinds: only what lacks
        #expect(ChapterGaps.notice(from: 3, to: 7, catalog: Catalog([3, 4, 7]), listed: [3, 7]) == .missing(.init(ranges: [5...6])))
    }

    @Test(arguments: ["es", "en"])
    func theTextsAreInBothLanguages(language: String) throws {
        let bundle = try #require(Bundle(path: Bundle.main.path(forResource: language, ofType: "lproj") ?? ""))
        func text(_ key: String, _ arguments: CVarArg...) -> String {
            String(format: bundle.localizedString(forKey: key, value: "", table: nil), arguments: arguments)
        }
        let texts = [
            text("CHAPTER_MISSING_%i", 25), text("CHAPTERS_MISSING_%i_FROM_%i_TO_%i", 7, 369, 375), text("CHAPTERS_MISSING_%i_%@", 2, "42 y 43"),
            text("MISSING_ONE"), text("MISSING_%i", 7)
        ]
        #expect(texts == (language == "es"
            ? ["Falta el capítulo 25", "Faltan 7 capítulos: del 369 al 375", "Faltan 2 capítulos: 42 y 43", "Falta 1", "Faltan 7"]
            : ["Chapter 25 is missing", "7 chapters are missing: 369 to 375", "2 chapters are missing: 42 y 43", "1 missing", "7 missing"]))
        #expect(!text("SKIPPING_1_CHAPTER").isEmpty)
    }

    // MARK: 3, 6 · the pages between chapters

    private static func chapters(_ numbers: [Float]) -> [AidokuRunner.Chapter] {
        numbers.map { .init(key: "c\($0)", chapterNumber: $0) }
    }

    /// What the page after `from` says, in a reader with the chapters `listed` of a series with `all`.
    @MainActor private func notice(_ from: Float, _ to: Float, listed: [Float], all: [Float]?, previous: Bool = false) -> String? {
        let chapters = Self.chapters(listed)
        let manga = AidokuRunner.Manga(sourceKey: "s51.lector", key: "m", title: "Huecos", chapters: chapters)
        let reader = ReaderViewController(source: nil, manga: manga, chapter: chapters[0], catalog: all.map { .init($0) })
        let page = ReaderPageViewController(type: .info(previous ? .previous : .next), delegate: reader)
        if previous {
            page.currentChapter = Self.chapters([to]).first
            page.previousChapter = Self.chapters([from]).first
        } else {
            page.currentChapter = Self.chapters([from]).first
            page.nextChapter = Self.chapters([to]).first
        }
        page.loadViewIfNeeded()
        guard let info = page.view.subviews.compactMap({ $0 as? ReaderInfoPageView }).first, !info.skippingChaptersView.isHidden else { return nil }
        return info.skippingChaptersLabel.text
    }

    @MainActor @Test(arguments: [false, true]) func thePageBetweenChapters(previous: Bool) {
        let gap = ChapterGaps.Gap(ranges: [42...43])
        #expect(notice(41, 44, listed: [44, 41], all: [41, 44], previous: previous) == gap.text)
        #expect(gap.text.contains("2") && gap.text.contains("42"))
        #expect(notice(-1, 1, listed: [1, -1], all: [-1, 1], previous: previous) == nil)
        #expect(notice(41, 42, listed: [42, 41], all: [41, 42], previous: previous) == nil)
        #expect(notice(41, 44, listed: [44, 41], all: nil, previous: previous) == nil)
    }

    /// Opened from the page of the series with «unread» on: 4, 5 and 6 are read, not missing.
    @MainActor @Test func whatAFilterHidesIsSaidAsToday() {
        let all = (1...7).map { Float($0) }
        #expect(notice(3, 7, listed: [7, 3, 2, 1], all: all) == String(format: NSLocalizedString("SKIPPING_CHAPTERS"), 3))
        #expect(notice(3, 5, listed: [7, 6, 5, 3, 2, 1], all: all) == NSLocalizedString("SKIPPING_1_CHAPTER"))
    }
}
