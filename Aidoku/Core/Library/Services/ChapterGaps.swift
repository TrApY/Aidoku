//
//  ChapterGaps.swift
//  Aidoku
//
//  SUWA-51 D22, D23: which chapters a series lacks. One rule for its page and the readers, over all its chapters
//  without any filter: a number exists if some chapter has it as its whole part (314.5 is 314). Only what lacks
//  between two of them counts. It can miss a gap (a series that starts its numbers again), never make one up.
//

import Foundation

enum ChapterGaps {
    /// Numbers that lack, in ranges from low to high.
    struct Gap: Hashable, Sendable {
        let ranges: [ClosedRange<Int>]

        var count: Int { ranges.reduce(0) { $0 + $1.count } }
    }

    /// What there is between a chapter and the next one the reader has.
    enum Notice: Hashable, Sendable {
        case missing(Gap)
        /// They exist, and a filter leaves them out of the reader's list.
        case hidden(Int)
    }

    /// The numbers of the whole series.
    struct Catalog: Equatable, Sendable {
        /// Low to high, each one once.
        let numbers: [Int]

        init(_ chapters: some Sequence<Float?>) {
            numbers = Set(chapters.compactMap(ChapterGaps.whole)).sorted()
        }

        /// All that lacks from the first to the last.
        var missingCount: Int {
            guard let first = numbers.first, let last = numbers.last else { return 0 }
            return last - first + 1 - numbers.count
        }

        /// What lacks strictly between two chapters, in any order. nil: nothing, or it can't be known.
        func gap(from: Float?, to: Float?) -> Gap? {
            guard let bounds = ChapterGaps.bounds(from, to), !numbers.isEmpty else { return nil }
            var ranges: [ClosedRange<Int>] = []
            var previous = bounds.lowerBound
            for number in numbers.filter({ $0 > bounds.lowerBound && $0 < bounds.upperBound }) + [bounds.upperBound] {
                if number > previous + 1 {
                    ranges.append(previous + 1...number - 1)
                }
                previous = number
            }
            return ranges.isEmpty ? nil : .init(ranges: ranges)
        }
    }

    /// `listed`: the chapters the reader has. With something missing and something hidden, only what is missing.
    static func notice(from: Float?, to: Float?, catalog: Catalog?, listed: [Float?]) -> Notice? {
        guard let catalog, let bounds = bounds(from, to) else { return nil }
        if let gap = catalog.gap(from: from, to: to) { return .missing(gap) }
        let listed = Set(listed.compactMap(whole))
        let hidden = catalog.numbers.filter { $0 > bounds.lowerBound && $0 < bounds.upperBound && !listed.contains($0) }
        return hidden.isEmpty ? nil : .hidden(hidden.count)
    }

    /// The whole part of a number; nil for the ones that are not one (-1 is «no number»).
    static func whole(_ number: Float?) -> Int? {
        guard let number, number >= 0, number < 1_000_000_000 else { return nil }
        return Int(number)
    }

    private static func bounds(_ from: Float?, _ to: Float?) -> ClosedRange<Int>? {
        guard let from = whole(from), let to = whole(to) else { return nil }
        return min(from, to)...max(from, to)
    }
}

// MARK: Texts
extension ChapterGaps.Gap {
    /// «Faltan 7 capítulos: del 369 al 375», «Falta el capítulo 25», «Faltan 3 capítulos: 11, 13 y 14».
    var text: String {
        if count == 1, let number = ranges.first?.lowerBound {
            return String(format: NSLocalizedString("CHAPTER_MISSING_%i"), number)
        }
        if ranges.count == 1, let range = ranges.first, range.count > 2 {
            return String(format: NSLocalizedString("CHAPTERS_MISSING_%i_FROM_%i_TO_%i"), count, range.lowerBound, range.upperBound)
        }
        let numbers = ranges.flatMap { range in
            range.count > 2 ? ["\(range.lowerBound)-\(range.upperBound)"] : range.map(String.init)
        }
        return String(format: NSLocalizedString("CHAPTERS_MISSING_%i_%@"), count, ListFormatter.localizedString(byJoining: numbers))
    }

    /// «Faltan 7».
    var shortText: String {
        count == 1 ? NSLocalizedString("MISSING_ONE") : String(format: NSLocalizedString("MISSING_%i"), count)
    }
}

extension ChapterGaps.Notice {
    var text: String {
        switch self {
            case let .missing(gap): gap.text
            case .hidden(1): NSLocalizedString("SKIPPING_1_CHAPTER")
            case let .hidden(count): String(format: NSLocalizedString("SKIPPING_CHAPTERS"), count)
        }
    }
}
