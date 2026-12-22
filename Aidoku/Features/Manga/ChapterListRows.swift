//
//  ChapterListRows.swift
//  Aidoku
//
//  SUWA-51 D25: the rows of the chapter list of a series: its chapters, each with the index it has in the list, and
//  between two of them a thin row that says which ones lack.
//

import AidokuRunner
import SwiftUI

struct ChapterListRow: Identifiable, Equatable {
    enum Content: Equatable {
        case chapter(AidokuRunner.Chapter, index: Int)
        case gap(ChapterGaps.Gap)
    }

    enum ID: Hashable {
        case chapter(Int)
        case gap(ChapterGaps.Gap)
    }

    let content: Content

    var id: ID {
        switch content {
            case let .chapter(_, index): .chapter(index)
            case let .gap(gap): .gap(gap)
        }
    }

    /// The gaps have a place only in a list by number (the source's order, or the chapter's), and whole: the chapters
    /// a filter hides would leave two far away ones together.
    static func showsGaps(sort: ChapterSortOption, filters: [ChapterFilterOption]) -> Bool {
        sort != .uploadDate && filters.isEmpty
    }

    static func rows(_ chapters: [AidokuRunner.Chapter], catalog: ChapterGaps.Catalog, showsGaps: Bool) -> [Self] {
        return chapters.enumerated().map { .init(content: .chapter($1, index: $0)) } // pendiente[P12#5]
    }
}

struct ChapterGapRow: View {
    let gap: ChapterGaps.Gap

    var body: some View {
        Label {
            Text(gap.text)
                .foregroundStyle(.secondary)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
        }
        .font(.footnote)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }
}
