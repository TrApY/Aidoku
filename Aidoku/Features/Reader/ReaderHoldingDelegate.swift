//
//  ReaderHoldingDelegate.swift
//  Aidoku (iOS)
//
//  Created by Skitty on 8/16/22.
//

import Foundation
import AidokuRunner

protocol ReaderHoldingDelegate: AnyObject {
    var barsHidden: Bool { get }
    /// The app in front for the reader (SUWA-12 I1): the webtoon changes chapter by scrolling only then (SUWA-17 H).
    var appActivity: ReaderAppActivity { get }

    func hideBars()

    func getNextChapter() -> AidokuRunner.Chapter?
    func getPreviousChapter() -> AidokuRunner.Chapter?
    /// What lacks, or a filter hides, between two chapters of the series (SUWA-51 D27).
    func chapterNotice(from: AidokuRunner.Chapter, to: AidokuRunner.Chapter) -> ChapterGaps.Notice?
    func setChapter(_ chapter: AidokuRunner.Chapter)

    func setCurrentPage(_ page: Int, position: Double?)
    /// The webtoon reader: the user went up inside the chapter entered from below by scrolling (SUWA-17 F3, G1).
    func movedUpIntoChapter()
    func setCurrentPages(_ pages: ClosedRange<Int>)
    func setPages(_ pages: [Page])
    func displayPage(_ page: Int) // show page on toolbar but don't set it as current page
    func setSliderOffset(_ offset: CGFloat)
    /// false if it didn't count (incognito, the app not in front)
    @discardableResult func setCompleted() -> Bool
    /// The webtoon reader: the screen it opened the chapter at, or the slider dropped the user at, shows the pages
    /// down to `page` (SUWA-39 R2-I1): what is seen counts as reached. `middle`: the page the middle of that screen is
    /// on (the transition after the last page is the total + 1), nil if it is not known (SUWA-41 M1).
    func webtoonScreenShows(upToPage page: Int, middle: Int?)
    /// The webtoon reader, before it writes «webtoon: transición final» to the journal: false when the user did not
    /// go down the chapter (SUWA-39 B1), whose refusal the reader's own completion writes. Nothing is written here.
    func webtoonDescentAllowsCompletion() -> Bool
}

extension ReaderHoldingDelegate {
    func chapterNotice(from: AidokuRunner.Chapter, to: AidokuRunner.Chapter) -> ChapterGaps.Notice? { nil }
    func movedUpIntoChapter() {}
    func webtoonScreenShows(upToPage page: Int, middle: Int?) {}
    func webtoonDescentAllowsCompletion() -> Bool { true }
}
