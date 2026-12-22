//
//  ReaderTransitionNoticeTests.swift
//  AidokuTests
//
//  SUWA-51 D26: the webtoon says what lacks in the transition between two chapters, inside the room it has: the
//  transition never changes its height.
//

import AidokuRunner
import Foundation
import Testing
import AsyncDisplayKit
import UIKit

@testable import Aidoku

private extension ASDisplayNode {
    var all: [ASDisplayNode] { [self] + (subnodes ?? []).flatMap(\.all) }
    var texts: [String] { all.compactMap { ($0 as? ASTextNode)?.attributedText?.string } }
}

@MainActor struct ReaderTransitionNoticeTests {
    private static let long = "El regreso del cazador que volvió del abismo después de diez mil años"

    private func chapter(_ number: Float) -> AidokuRunner.Chapter {
        .init(key: "c\(number)", title: Self.long, chapterNumber: number)
    }

    /// The transition laid out in a strip `width` wide with `margin` % of side margin.
    private func transition(_ to: Float, lacks: ClosedRange<Int>?, width: CGFloat, margin: CGFloat) -> ReaderWebtoonTransitionNode {
        let node = ReaderWebtoonTransitionNode(
            transition: .init(type: .next, from: chapter(368), to: chapter(to), gap: lacks.map { .init(ranges: [$0]) }),
            pillarboxLayoutState: .init()
        )
        node.pillarbox = margin > 0
        node.pillarboxPortrait = margin
        layOut(node, width: width)
        return node
    }

    private func layOut(_ node: ASCellNode, width: CGFloat) {
        // the font follows the width it gets, and then it is laid out again
        for _ in 0..<3 {
            let range = ASSizeRange(min: CGSize(width: width, height: 0), max: CGSize(width: width, height: .greatestFiniteMagnitude))
            node.frame = CGRect(origin: .zero, size: node.layoutThatFits(range).size)
            _ = node.view
            node.view.layoutIfNeeded()
            node.all.forEach { $0.layoutIfNeeded() }
        }
    }

    @Test(arguments: [390, 1024] as [CGFloat], [0, 15, 50] as [CGFloat])
    func theNoticeFitsBetweenTheTitles(width: CGFloat, margin: CGFloat) throws {
        let node = transition(376, lacks: 369...375, width: width, margin: margin)
        let gap = ChapterGaps.Gap(ranges: [369...375])
        let box = try #require(node.all.compactMap { $0 as? ReaderTransitionNode }.first)
        let notice = try #require(
            box.all.compactMap { $0 as? ASTextNode }.first { [gap.text, gap.shortText, "7"].contains($0.attributedText?.string) },
            "no notice at \(width) with \(margin) %: \(box.texts)"
        )
        let icon = try #require(box.all.compactMap { $0 as? ASImageNode }.first)
        if margin < 50 || width > 500 {
            #expect(notice.attributedText?.string == gap.text)
        }
        let frame = box.view.convert(notice.view.bounds, from: notice.view).union(box.view.convert(icon.view.bounds, from: icon.view))
        #expect(notice.bounds.width > 5 && notice.bounds.height > 5)
        #expect(box.bounds.contains(frame), "\(frame) in \(box.bounds)")
        #expect(!notice.isTruncated)
        for text in box.all.compactMap({ $0 as? ASTextNode }) where text !== notice {
            let other = box.view.convert(text.view.bounds, from: text.view)
            #expect(!frame.insetBy(dx: 0, dy: 0.5).intersects(other), "over «\(text.attributedText?.string ?? "")»")
            #expect(box.bounds.insetBy(dx: -0.5, dy: -0.5).contains(other))
        }
        #expect(node.bounds.height == transition(369, lacks: nil, width: width, margin: margin).bounds.height)
    }

    /// 19.5 pt wide: there is no room, and nothing else changes.
    @Test func withoutRoomThereIsNoNotice() {
        let node = transition(376, lacks: 369...375, width: 390, margin: 95)
        let same = transition(369, lacks: nil, width: 390, margin: 95)
        #expect(node.all.allSatisfy { !($0 is ASImageNode) })
        #expect(node.bounds == same.bounds)
        #expect(node.texts.count == same.texts.count)
        // where there is room, it is there
        #expect(transition(376, lacks: 369...375, width: 390, margin: 0).all.contains { $0 is ASImageNode })
    }

    /// The numbers of the series came after the transition was made.
    @Test func aNoticeThatComesLater() {
        let node = transition(376, lacks: nil, width: 390, margin: 0)
        let height = node.bounds.height
        #expect(node.all.allSatisfy { !($0 is ASImageNode) })
        node.setGap(.init(ranges: [369...375]))
        layOut(node, width: 390)
        #expect(node.texts.contains(ChapterGaps.Gap(ranges: [369...375]).text))
        #expect(node.bounds.height == height)
    }
}

extension ImagePipelineSwappingTests.ReaderReturnPositionTests {
    /// Opened from the history or the library: the numbers come from what is stored.
    @Test(arguments: [[1, 5], [1, 2, 3, 4, 5]] as [[Float]])
    func theWebtoonSaysWhatLacksFromWhatIsStored(stored: [Float]) async throws {
        let c5 = AidokuRunner.Chapter(key: "c5", chapterNumber: 5)
        let manga = manga("huecos-\(stored.count)", [c5, c1])
        let library = DataRepositories.shared.library
        await library.add(manga, chapters: stored.reversed().map { .init(key: "c\(Int($0))", chapterNumber: $0) }, defaultCategory: nil, adoptChapterFlags: nil)
        let opened = try await webtoon(manga, on: c1)
        #expect(try await eventually { opened.reader.catalog?.numbers == stored.map { Int($0) } })
        let last = IndexPath(item: Self.pageCount + 1, section: 0)
        func texts() -> [String] { opened.webtoon.collectionNode.nodeForItem(at: last)?.texts ?? [] }
        func state() -> String {
            let list = opened.webtoon.collectionNode
            let node = list.nodeForItem(at: last)
            let sections = (0..<list.numberOfSections).map { list.numberOfItems(inSection: $0) }
            return "\(texts()) y \(list.contentOffset.y) of \(list.view.contentSize.height), sections \(sections), "
                + "\(node?.all.count ?? 0) nodes, visible \(list.indexPathsForVisibleItems)"
        }
        let notice = ChapterGaps.Gap(ranges: [2...4]).text
        // down to the end, where it is laid out
        func scrollToTheEnd() {
            let webtoon = opened.webtoon
            webtoon.scrollViewWillBeginDragging(webtoon.scrollView)
            let y = webtoon.collectionNode.view.contentSize.height - webtoon.collectionNode.bounds.height
            webtoon.scrollView.setContentOffset(CGPoint(x: 0, y: y), animated: false)
            webtoon.scrollViewDidEndDragging(webtoon.scrollView, willDecelerate: false)
        }
        // (the pages change size as they load)
        #expect(try await eventually {
            scrollToTheEnd()
            return !texts().isEmpty
        }, "\(state())")
        if stored.count == 2 {
            #expect(try await eventually { texts().contains(notice) }, "\(state())")
        } else {
            // they exist and the reader's list does not have them: the webtoon says nothing
            #expect(opened.reader.chapterNotice(from: c1, to: c5) == .hidden(3))
            #expect(!texts().contains(notice))
        }
        await opened.close()
        await library.remove(manga.identifier)
    }
}
