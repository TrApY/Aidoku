//
//  ReaderWebtoonViewController.swift
//  Aidoku (iOS)
//
//  Created by Skitty on 9/27/22.
//

import AidokuRunner
import AsyncDisplayKit
import Nuke
import UIKit

class ReaderWebtoonViewController: ZoomableCollectionViewController {
    let viewModel: ReaderWebtoonViewModel
    weak var delegate: ReaderHoldingDelegate?

    var chapter: AidokuRunner.Chapter?
    var readingMode: ReadingMode = .webtoon {
        didSet {
            let layout = collectionNode.collectionViewLayout as? VerticalContentOffsetPreservingLayout
            layout?.spacing = readingMode == .webtoon ? 0 : 15
            collectionNode.invalidateCalculatedLayout()
        }
    }

    private let pillarboxLayoutState = ReaderPillarboxLayoutState()

    // Indicates if infinite scroll is enabled
    private lazy var infinite = UserDefaults.standard.bool(forKey: "Reader.verticalInfiniteScroll")
    // How many pages before the end of the last chapter the next one starts loading, and how many pages after the
    // screen are loaded and measured before they show (SUWA-17 C)
    private lazy var pagesToPreload = UserDefaults.standard.integer(forKey: "Reader.pagesToPreload")
    // How many chapters we allow to be held in memory
    private let maxRetainedChapters = 3
    private var loadingPrevious = false
    /// The last page on screen when the pages around it were last asked to be measured.
    private var measuredAheadFrom: IndexPath?
    /// After a memory warning nothing is measured ahead for a while.
    /// Until when nothing is measured ahead, after a memory warning (internal for the tests).
    var measureAheadPausedUntil: Date?
    /// The pages that may hold a decoded image (SUWA-29 B): the one right above the screen, the ones on screen and the
    /// ones that start within the 4 screens below it (Texture's preload range), at least «pages to preload» + 2
    /// from the first one on screen and at most `decodeMaxPages` from it. After a memory warning, for as long as
    /// nothing is measured ahead, only «pages to preload» + 2 from the first one on screen, as before (SUWA-17 E1).
    private let decodeWindow = NSHashTable<ReaderWebtoonPageNode>.weakObjects()
    /// How many screens below the screen the pages may hold a decoded image.
    static let decodeScreensBelow: CGFloat = 4
    /// At most this many pages from the first one on screen (pages much shorter than the screen).
    static let decodeMaxPages = 24
    /// At most this many bytes of decoded images in the pages beyond the ones there were before (on screen and
    /// «pages to preload» + 2 from the first one on it): wide and short pages fit many more in 4 screens.
    static let decodeExtraBytes = 150 * 1024 * 1024
    /// The widest image decoded in this reader, in pixels: what the next pages are guessed to be decoded at.
    private var widestImagePixels: CGFloat = 0
    /// The pages out of it that could not let go of their image yet (on screen for Texture a moment longer).
    private let decodeLeaving = NSHashTable<ReaderWebtoonPageNode>.weakObjects()
    private var loadingNext = false
    /// The data of the pages coming from the network, to the disk cache without decoding them (SUWA-29 C): when they get
    /// into the preload range their image comes from the disk. Leaving the reader stops it, and the pages that are no
    /// longer among the next ones stop.
    private lazy var pagePrefetcher: ImagePrefetcher = {
        let prefetcher = ImagePrefetcher(pipeline: .shared, destination: .diskCache, maxConcurrentRequestCount: 2)
        // after the pages loading to show and the measuring ahead
        prefetcher.priority = .veryLow
        return prefetcher
    }()
    /// What it is downloading now, by address.
    private var prefetching: [URL: ImageRequest] = [:]
    /// Which downloading ahead is the current one (SUWA-29 F1): the requests made ready for a chapter no longer shown,
    /// or after leaving the reader (the source's request is awaited first), start nothing.
    private var downloadAheadGeneration = 0
    /// How many pages after the last one on screen have their data downloaded ahead.
    static let pagesToDownloadAhead = 10
    /// The reader is shown (between viewWillAppear and viewWillDisappear): only then is anything downloaded ahead.
    private var isInFront = true

    // The chapters currently shown in the reader view (readable for the tests)
    private(set) var chapters: [AidokuRunner.Chapter] = []
    // The pages corresponding to the `chapters` variable
    private var pages: [[Page]] = []
    /// Tests (SUWA-39): told right after `chapters` and `pages` changed (a chapter put in or trimmed) and before the
    /// collection applies the batch: for that moment the collection has other sections than the arrays.
    var onSectionsMutated: (() -> Void)?
    /// Tests (SUWA-39): says whether the user is touching the content, instead of the scroll view's own state.
    var isUserTouchingOverride: (() -> Bool)?
    /// How many changes of the sections (a chapter put in or trimmed, above or below) are going on (SUWA-39 A1). From
    /// right before `chapters` and `pages` change until the collection has applied the batch and the screen is on the
    /// anchor again, the collection has other sections than the arrays: nobody moves the anchor, the chapter, the page
    /// reported or the completion then. A count and not a flag: a chapter in above and one below may overlap.
    private var sectionChanges = 0
    var isChangingSections: Bool { sectionChanges > 0 }
    /// Which stretch of changes of the sections is the current one: a new chapter (`setChapter`) starts another one, and
    /// the changes of the one before, which may never come back, no longer count (SUWA-39 R2-m2).
    private var sectionGeneration = 0
    /// Tests (SUWA-39 R2): awaited right before the collection applies a batch of sections, with the arrays already
    /// changed; one that never comes back stands for a batch that never ends.
    var sectionBatchGate: (() async -> Void)?
    /// Tests (SUWA-39 R2): awaited by `setChapter` before the pages of the new chapter are asked for: until it comes
    /// back the reader still has the pages of the chapters before.
    var pagesLoadGate: (() async -> Void)?
    /// Tests (SUWA-41 M3): awaited by `appendNextChapter` and `prependPreviousChapter` once they know there is a chapter
    /// to bring in and no one else is bringing it, right before its pages are asked for: one that never comes back
    /// stands for a load that is still going.
    var adjacentPreloadGate: (() async -> Void)?
    /// Tests (SUWA-41 M3): whether a load of the next / the previous chapter is going on.
    var isLoadingNext: Bool { loadingNext }
    var isLoadingPrevious: Bool { loadingPrevious }
    /// The screen the chapter opened at (or the slider dropped the user at) still has to tell the pages it shows: the
    /// user has not moved yet (SUWA-39 R2-I1).
    private var screenReachPending = false
    /// SUWA-41 M1: where the screen was at the first gesture after the chapter opened (or when the slider was let go):
    /// how far the bottom of the screen was from the bottom of the chapter's final transition, in the chapter's own
    /// coordinates, so a layout that moves the offset (pages above measured, a chapter put in above or trimmed) does not
    /// move it. The screen «went down» when that gap is smaller than this one by more than a point.
    private var screenGapAtTheFirstGesture: CGFloat?
    /// The page the screen was on was told again when it first went down from the one of the first gesture (SUWA-41 M1, A2).
    private var screenWentDownTold = false
    /// A check of the end (`checkInfiniteLoad`) was left undone because the pages of the chapter being opened were not
    /// there yet: it is made when they are (SUWA-39 R3-H2).
    private var infiniteLoadSkipped = false
    /// The check of the end that `setChapter` made again when the pages of the new chapter came was for a gesture on the
    /// chapter before, not on this one: until the user's first gesture on it (a drag, a page-turn tap, the auto scroll,
    /// the slider) nothing completes it or is noted about it, whichever check of the end (the retry itself, or the one at
    /// the end of a change of sections it started) finds its end on screen (SUWA-41 M2, A6).
    private var completionWaitsForGesture = false
    private var dictionaryOverlayTapHandler: ((String, String, CGRect, [CGRect]) -> Void)?
    private var dictionaryOverlayInteractionMode: DictionaryOverlayInteractionMode = .none

    // Indicates if the page slider is currently in use
    private var isSliding = false
    // Indicates if a zoom gesture is in progress
    var isZooming = false
    // Indicates if a scroll is in progress
    private var isScrolling = false
    // Indicates if an info refresh should be done if info pages are off screen
    private var needsInfoRefresh = false
    /// The screen is being put on the anchor (its own scrolls are not the user's nor to be put back).
    private var applyingAnchor = false
    private(set) var isContentScrolling = false {
        didSet {
            guard isContentScrolling != oldValue else { return }
            onContentScrollingChange?(isContentScrolling)
        }
    }

    // Stores the last calculated page number
    /// Reports only real page changes, and the first page of each chapter.
    private var pageReports = PageReportFilter()
    /// Where the user is reading (SUWA-19): this point of this item at this height of the screen. Only the user
    /// moves it (dragging and its deceleration, the auto scroll, turning a page, the slider, a zoom that ends) and
    /// opening a chapter, which puts the top of its page at the top of the screen; the page reported is the
    /// anchor's. Before, the page was the one in the middle of the screen, and the pages above growing as their
    /// images loaded made it the one before (SUWA-16: openingPageHold held the opening page until the user moved).
    private(set) var anchor: ReadingAnchor?
    /// The anchor was written by the user (not the opening one): only then is its fraction reported (SUWA-19 D12).
    private var anchorIsTheUsers = false
    /// The position last reported with a page (page + fraction), to report a new fraction of the same page.
    private var reportedPosition: Double?
    /// Where in its start page the next chapter opened with setChapter goes (0 its top, 1 its bottom), in the
    /// middle of the screen; nil: the top of the page at the top of the screen (SUWA-19 D12, D14).
    var openingFraction: Double?
    /// Entering the previous chapter from below by scrolling: how far into its section the screen was. Once the
    /// user goes half a screen further up inside it, they are reading it (SUWA-17 F3: a chapter of one page, or a
    /// last page taller than the screen, has no page before the last to report).
    private var enteredFromBelowAt: CGFloat?
    /// After going up inside it: where the user entered and the highest point they went up to. Going down after
    /// going a whole screen above where they entered is reading it: its page is told again (SUWA-17 G1).
    private var wentUpInside: (entry: CGFloat, highest: CGFloat)?
    /// The user is dragging the content, or it decelerates after their drag: not the layout moving it (SUWA-17 G2).
    private var userIsScrolling = false
    /// Turning a page (tap, key): its scroll may take the reader into another chapter (SUWA-17 H).
    private var turningPage = false
    /// Chapters whose end this reader already wrote to the completion journal (once each).
    private var journaledEnds = Set<String>()

    private var autoScrollDisplayLink: CADisplayLink?
    private var autoScrollLastTimestamp: CFTimeInterval?
    private var autoScrollPausedForUserInteraction = false

    private(set) var isAutoScrolling = false {
        didSet {
            guard isAutoScrolling != oldValue else { return }
            // keep the screen awake while auto scrolling, since the user isn't touching it
            UIApplication.shared.isIdleTimerDisabled = isAutoScrolling
            onAutoScrollStateChange?(isAutoScrolling)
        }
    }
    var onAutoScrollStateChange: ((Bool) -> Void)?
    var onContentScrollingChange: ((Bool) -> Void)?

    init(
        source: AidokuRunner.Source?,
        manga: AidokuRunner.Manga,
        temporaryPageStore: ReaderTemporaryPageStore
    ) {
        self.viewModel = ReaderWebtoonViewModel(
            source: source,
            manga: manga,
            temporaryPageStore: temporaryPageStore
        )
        super.init(layout: VerticalContentOffsetPreservingLayout())
    }

    deinit {
        autoScrollDisplayLink?.invalidate()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        isInFront = true
        // back in front: the next scroll asks again for the pages after the screen
        measuredAheadFrom = nil
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // leaving the reader (or another reader taking its place): the data of the pages coming stops, and nothing
        // more is asked for while it is away (its layout still moves as it goes) (SUWA-29 C)
        isInFront = false
        stopDownloadingAhead()
    }

    override func configure() {
        super.configure()

        collectionNode.delegate = self
        collectionNode.dataSource = self
//        collectionNode.view.prefetchDataSource = self
//        collectionNode.isPrefetchingEnabled = true

        // More ahead than Texture's own ranges, in screens (SUWA-29 B): the pages are put in their cells (display) from 2
        // screens below the screen (before, 1) and load from 4 screens below (preload; before, 2.5), so a quick scroll
        // does not get to a page that is still black. Texture's own ranges with little memory, as before. «Leading» is
        // below the screen: the collection inside never scrolls itself (the zoom view's scroll view does), so Texture
        // keeps the direction it starts with, down.
        let textureDisplay = collectionNode.tuningParameters(for: .display)
        let texturePreload = collectionNode.tuningParameters(for: .preload)
        let display = ASRangeTuningParameters(leadingBufferScreenfuls: 2, trailingBufferScreenfuls: 0.75)
        let preload = ASRangeTuningParameters(leadingBufferScreenfuls: 4, trailingBufferScreenfuls: 1.5)
        collectionNode.setTuningParameters(display, for: .display)
        collectionNode.setTuningParameters(preload, for: .preload)
        // override texture's automatic decreased preloading range
        collectionNode.setTuningParameters(display, for: .minimum, rangeType: .display)
        collectionNode.setTuningParameters(preload, for: .minimum, rangeType: .preload)
        collectionNode.setTuningParameters(textureDisplay, for: .lowMemory, rangeType: .display)
        collectionNode.setTuningParameters(texturePreload, for: .lowMemory, rangeType: .preload)

        scrollView.contentInset = .zero
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.bounces = false // bouncing can cause issues with page appending
        scrollView.scrollsToTop = false // dont want status bar tap to work
        scrollView.panGestureRecognizer.addTarget(self, action: #selector(handleAutoScrollPan(_:)))
        scrollNode.insetsLayoutMarginsFromSafeArea = false

        scrollView.topEdgeEffect.style = .soft
        scrollView.bottomEdgeEffect.style = .soft
        collectionNode.view.topEdgeEffect.isHidden = true
        collectionNode.view.bottomEdgeEffect.isHidden = true

        collectionNode.contentInset = .zero
        collectionNode.showsVerticalScrollIndicator = false
        collectionNode.showsHorizontalScrollIndicator = false
        collectionNode.view.contentInsetAdjustmentBehavior = .never
        collectionNode.view.bounces = false
        collectionNode.view.scrollsToTop = false

        collectionNode.automaticallyManagesSubnodes = true
        collectionNode.shouldAnimateSizeChanges = false
        collectionNode.insetsLayoutMarginsFromSafeArea = false

        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 5
        updateDoubleTapZoomSetting()

        zoomView.onZoomScaleChanged = { [weak self] scale in
            self?.setLiveTextButtonHidden(scale != 1)
        }
        // a double tap's zoom is the user moving; the layout puts the screen on the anchor (SUWA-19)
        zoomView.onZoomAnimationEnded = { [weak self] in
            guard let self else { return }
            self.writeAnchorFromScreen()
            // the chapter follows the anchor now, not at the next scroll event (hallazgo 5)
            self.scrollViewDidScroll(self.collectionNode.view)
        }
        (collectionNode.collectionViewLayout as? VerticalContentOffsetPreservingLayout)?.anchorTarget = { [weak self] in
            self?.anchorTarget()
        }
        // pages that grow or shrink with the screen still move the ones below in or out of the pages to decode
        // (SUWA-29 B): those follow at the next turn, not only when the screen moves
        zoomView.onContentSizeChanged = { [weak self] in
            self?.scheduleDecodeWindowUpdate()
        }

        // set initial portrait state before view presentation
        let isPortrait = view.bounds.size.height >= view.bounds.size.width
        pillarboxLayoutState.setIsPortrait(isPortrait)
    }

    override func observe() {
        addObserver(forName: "Reader.verticalInfiniteScroll") { [weak self] notification in
            self?.infinite = notification.object as? Bool ?? UserDefaults.standard.bool(forKey: "Reader.verticalInfiniteScroll")
        }
        for key in [
            "Reader.disableDoubleTap",
            AppSettings.dictionary.enable.key,
            AppSettings.dictionary.lookupGesture.key,
            AppSettings.dictionary.restrictOCRLanguages.key,
            AppSettings.dictionary.restrictedOCRLanguages.key
        ] {
            addObserver(forName: key) { [weak self] _ in
                self?.updateDoubleTapZoomSetting()
            }
        }
        addObserver(forName: "Reader.pagesToPreload") { [weak self] notification in
            self?.pagesToPreload = notification.object as? Int
                ?? UserDefaults.standard.integer(forKey: "Reader.pagesToPreload")
        }
        addObserver(forName: .readerShowingBars) { [weak self] _ in
            self?.setLiveTextButtonHidden(false)
        }
        addObserver(forName: .readerHidingBars) { [weak self] _ in
            self?.setLiveTextButtonHidden(true)
        }

        addObserver(forName: UIApplication.didReceiveMemoryWarningNotification.rawValue) { [weak self] _ in
            LogManager.logger.warn("Received memory warning in webtoon reader")
            // the pages stop being measured ahead for half a minute (each one cancels its own)
            self?.measureAheadPausedUntil = Date().addingTimeInterval(30)
            self?.measuredAheadFrom = nil

            // clear image memory cache
            ImagePipeline.shared.configuration.imageCache?.removeAll()
        }
    }

    enum ScreenPosition {
        case top
        case middle
        case bottom
    }

    /// Get the current row of the page view at `pos`
    func getCurrentPagePath(pos: ScreenPosition = .middle) -> IndexPath? {
        let additional: CGFloat
        switch pos {
            case .top: additional = 0
            case .middle: additional = collectionNode.bounds.height / 2
            case .bottom: additional = collectionNode.bounds.height
        }
        let currentPoint = CGPoint(x: collectionNode.contentOffset.x, y: collectionNode.contentOffset.y + additional)
        return collectionNode.indexPathForItem(at: currentPoint)
    }

    func getCurrentPage() -> Int {
        guard
            let chapter = chapter,
            let chapterIndex = chapters.firstIndex(of: chapter),
            let currentPages = pages[safe: chapterIndex]
        else { return 0 }
        let pageRow = getCurrentPagePath()?.row ?? 0
        let hasStartInfo = currentPages.first?.type != .imagePage
        return min(
            max(pageRow + (hasStartInfo ? 0 : 1), 0),
            currentPages.count - (hasStartInfo ? 1 : 0)
        )
    }

    /// The anchor at the middle of the screen now: the item there and where in it (SUWA-19).
    func anchorAtScreen() -> ReadingAnchor? {
        // the collection's sections are the reader's chapters (not in the middle of a batch: its section 2 would be
        // another chapter), as anchorTarget asks (SUWA-39 A2)
        guard
            collectionNode.view.numberOfSections == pages.count,
            let path = getCurrentPagePath(),
            let sectionPages = pages[safe: path.section],
            collectionNode.view.numberOfItems(inSection: path.section) == sectionPages.count,
            let chapter = chapters[safe: path.section],
            sectionHolds(chapterAt: path.section),
            let frame = collectionNode.collectionViewLayout.layoutAttributesForItem(at: path)?.frame,
            let found = ReadingAnchorGeometry.locate(
                lineY: collectionNode.contentOffset.y + collectionNode.bounds.height / 2,
                frames: [(item: path.item, frame: frame)]
            )
        else { return nil }
        // measured: the cell has another height than the provisional one (what the layout sees, not the node:
        // the node may know its ratio a pass before its cell has it)
        let node = collectionNode.nodeForItem(at: path) as? ReaderWebtoonPageNode
        return ReadingAnchor(
            chapterKey: chapter.key,
            item: found.item,
            fraction: found.fraction,
            screenFraction: 0.5,
            measured: node.map { abs(frame.height - $0.provisionalHeight(forWidth: frame.width)) > 0.5 } ?? true
        )
    }

    /// The user moved: the anchor is where the middle of the screen is now (nothing there: it stays). Not with the
    /// app out of front (SUWA-19 I7).
    private func writeAnchorFromScreen() {
        guard !isChangingSections, delegate?.appActivity.isActive ?? true, let new = anchorAtScreen() else { return }
        anchor = new
        anchorIsTheUsers = true
    }

    /// The position saved with `page` (D12): the page plus the anchor's fraction rounded down to a tenth, when the
    /// user put the anchor on that page (an image page); nil otherwise (the history keeps what it had). The anchor's
    /// page, as anchorPage() counts it: a chapter put in below starts with its first page, not with a transition
    /// (SUWA-19 revisión, hallazgo 1).
    private func positionToReport(page: Int) -> Double? {
        guard
            anchorIsTheUsers,
            let anchor,
            let chapter,
            anchor.chapterKey == chapter.key,
            anchorPage() == page,
            let chapterIndex = chapters.firstIndex(of: chapter),
            let shown = pages[safe: chapterIndex]?[safe: anchor.item],
            shown.type == .imagePage,
            // not a text page: a text reader reads scrollPosition as its 0...1 progress (hallazgo 3)
            !shown.isTextPage
        else { return nil }
        return Double(page) + min(floor(Double(anchor.fraction) * 10) / 10, 0.9)
    }

    /// Where the layout puts the screen: the anchor's item and point (SUWA-19). Nothing while a zoom goes on (the
    /// gesture moves the content), nor while the collection does not have the reader's chapters yet (a batch not
    /// applied: the section would be another chapter's). An anchor taken on a page with its provisional height
    /// keeps its distance to the top of the page once the page has its real one (D6).
    private func anchorTarget() -> (indexPath: IndexPath, fraction: CGFloat, screenFraction: CGFloat)? {
        guard
            !isZooming,
            !zoomView.isAnimatingZoom,
            var anchor,
            let section = chapters.firstIndex(where: { $0.key == anchor.chapterKey }),
            collectionNode.view.numberOfSections == pages.count,
            let sectionPages = pages[safe: section],
            sectionHolds(chapterAt: section),
            collectionNode.view.numberOfItems(inSection: section) == sectionPages.count,
            anchor.item < sectionPages.count
        else { return nil }
        let path = IndexPath(item: anchor.item, section: section)
        if
            !anchor.measured,
            let node = collectionNode.nodeForItem(at: path) as? ReaderWebtoonPageNode,
            let frame = collectionNode.collectionViewLayout.layoutAttributesForItem(at: path)?.frame,
            frame.height > 0
        {
            let provisional = node.provisionalHeight(forWidth: frame.width)
            if abs(frame.height - provisional) > 0.5 {
                anchor = ReadingAnchorGeometry.measured(anchor, provisionalHeight: provisional, realHeight: frame.height)
                self.anchor = anchor
            }
        }
        return (path, anchor.fraction, anchor.screenFraction)
    }

    /// Whether the pages of the section are the ones of its chapter: while `setChapter` waits for the pages of the new
    /// chapter, `chapters` has it and `pages` and the collection still have the old ones, so a section of the
    /// collection read through `chapters` would put the new chapter on the old chapter's geometry (SUWA-39 R2-I2). The
    /// first image page of the section says whose it is (a transition's `chapterId` is not always the chapter's key).
    private func sectionHolds(chapterAt section: Int) -> Bool {
        guard
            let chapter = chapters[safe: section],
            let first = pages[safe: section]?.first(where: { $0.type == .imagePage })
        else { return false }
        return first.chapterId == chapter.key
    }

    /// The lowest page of the current chapter that shows on the screen now, whole or in part (SUWA-39 R2-I1); nil if
    /// none does or the collection is not the reader's chapters (a batch not applied).
    func lowestVisiblePage() -> Int? {
        guard
            !isChangingSections,
            let chapter,
            let chapterIndex = chapters.firstIndex(of: chapter),
            // not while the pages of the chapter are still the old ones (SUWA-39 R3-H2)
            sectionHolds(chapterAt: chapterIndex),
            let chapterPages = pages[safe: chapterIndex],
            collectionNode.view.numberOfSections == pages.count
        else { return nil }
        let viewport = CGRect(origin: collectionNode.contentOffset, size: collectionNode.bounds.size)
        let offset = chapterPages.first?.type != .imagePage ? 0 : 1
        let attributes = collectionNode.collectionViewLayout.layoutAttributesForElements(in: viewport) ?? []
        return attributes
            .filter {
                $0.indexPath.section == chapterIndex
                    && chapterPages[safe: $0.indexPath.item]?.type == .imagePage
                    && $0.frame.intersection(viewport).height > 0
            }
            .map { $0.indexPath.item + offset }
            .max()
    }

    /// The first thing the user does after the chapter opened or the slider dropped them: the screen they were looking
    /// at counts (SUWA-39 R2-I1). `force`: right now, whether or not the screen was pending.
    private func noteScreenReach(force: Bool = false) {
        guard screenReachPending || force else { return }
        // nothing to tell yet (the batch is not applied, the pages are not there): the screen is still pending
        // (SUWA-39 R3-H5)
        guard let page = lowestVisiblePage() else { return }
        screenReachPending = false
        // the page in the middle of the screen and where the screen is, taken now, before anything moves (SUWA-41 M1)
        screenGapAtTheFirstGesture = gapToTheEndOfTheChapter()
        screenWentDownTold = false
        delegate?.webtoonScreenShows(upToPage: page, middle: screenMiddlePage())
    }

    /// The page the middle of the screen shows, counted as `getCurrentPage()` counts them but only when the collection is
    /// the reader's chapters (as `lowestVisiblePage()`): the transition after the last page is the total + 1, and so is
    /// the middle of a screen that is below the chapter's section (SUWA-41 M1, A4).
    func screenMiddlePage() -> Int? {
        guard
            !isChangingSections,
            let chapter,
            let chapterIndex = chapters.firstIndex(of: chapter),
            sectionHolds(chapterAt: chapterIndex),
            let chapterPages = pages[safe: chapterIndex],
            collectionNode.view.numberOfSections == pages.count
        else { return nil }
        let hasStartInfo = chapterPages.first?.type != .imagePage
        let hasEndInfo = chapterPages.last?.type != .imagePage
        let total = chapterPages.count - (hasStartInfo ? 1 : 0) - (hasEndInfo ? 1 : 0)
        let middle = CGPoint(
            x: collectionNode.contentOffset.x,
            y: collectionNode.contentOffset.y + collectionNode.bounds.height / 2
        )
        guard let path = collectionNode.indexPathForItem(at: middle) else {
            // nothing under the middle: past the end of what is loaded
            return middle.y >= collectionNode.view.contentSize.height ? total + 1 : nil
        }
        if path.section > chapterIndex { return total + 1 }
        if path.section < chapterIndex { return nil }
        return min(max(path.row + (hasStartInfo ? 0 : 1), 0), chapterPages.count - (hasStartInfo ? 1 : 0))
    }

    /// How far the bottom of the screen is from the bottom of the current chapter's last item (its final transition),
    /// in the chapter's own coordinates; nil if the collection is not the reader's chapters (SUWA-41 M1, A1).
    private func gapToTheEndOfTheChapter() -> CGFloat? {
        guard
            !isChangingSections,
            let chapter,
            let chapterIndex = chapters.firstIndex(of: chapter),
            sectionHolds(chapterAt: chapterIndex),
            let chapterPages = pages[safe: chapterIndex],
            collectionNode.view.numberOfSections == pages.count,
            let last = collectionNode.collectionViewLayout.layoutAttributesForItem(at: IndexPath(item: chapterPages.count - 1, section: chapterIndex))
        else { return nil }
        return last.frame.maxY - (collectionNode.contentOffset.y + collectionNode.bounds.height)
    }

    /// Whether the screen went down since the first gesture after the chapter opened (or the slider was let go): the
    /// bottom of the screen is nearer the end of the chapter than it was then, by more than a point (SUWA-41 M1, A1).
    var screenWentDownSinceTheFirstGesture: Bool {
        guard let reference = screenGapAtTheFirstGesture, let gap = gapToTheEndOfTheChapter() else { return false }
        return gap < reference - 1
    }

    /// The page of the anchor, counted as getCurrentPage() counts them, when it is in the current chapter.
    private func anchorPage() -> Int? {
        guard
            let anchor,
            let chapter,
            anchor.chapterKey == chapter.key,
            let chapterIndex = chapters.firstIndex(of: chapter),
            let currentPages = pages[safe: chapterIndex]
        else { return nil }
        let hasStartInfo = currentPages.first?.type != .imagePage
        return min(
            max(anchor.item + (hasStartInfo ? 0 : 1), 0),
            currentPages.count - (hasStartInfo ? 1 : 0)
        )
    }

    /// The pages the reader asked to measure themselves ahead and still wants measured: the ones that leave it
    /// (left behind) stop (SUWA-17 E2).
    private let measureWanted = NSHashTable<ReaderWebtoonPageNode>.weakObjects()
    nonisolated let measureWantedIDs = ReaderDecodeWindow()

    nonisolated func wantsMeasure(_ node: ReaderWebtoonPageNode) -> Bool {
        measureWantedIDs.contains(node)
    }

    /// The same pages, to be asked from the pages' own callbacks.
    nonisolated let decodeWindowIDs = ReaderDecodeWindow()

    /// Whether the page may load and decode its image now (the ones on screen always may).
    nonisolated func mayDecode(_ node: ReaderWebtoonPageNode) -> Bool {
        decodeWindowIDs.contains(node)
    }

    /// Moves the pages that may hold a decoded image with the screen (not while zooming: the pages keep theirs): the ones that come in load, the ones that
    /// leave let go of their image (SUWA-17 E1).
    private func updateDecodeWindow() {
        guard
            !isZooming,
            let first = getCurrentPagePath(pos: .top) ?? getCurrentPagePath(),
            let last = getCurrentPagePath(pos: .bottom) ?? getCurrentPagePath()
        else { return }
        // after a memory warning, as few as before (the pause of the measuring ahead)
        let reduced = measureAheadPausedUntil.map { $0 > Date() } ?? false
        let layout = collectionNode.collectionViewLayout
        let limitY = collectionNode.contentOffset.y + collectionNode.bounds.height * (1 + Self.decodeScreensBelow)
        var window: [ReaderWebtoonPageNode] = []
        // only pages of the chapters shown: after another chapter is opened, the old ones are there until its pages come
        let shown = Set(chapters.map(\.key))
        func pageNode(at path: IndexPath) -> ReaderWebtoonPageNode? {
            (collectionNode.nodeForItem(at: path) as? ReaderWebtoonPageNode).flatMap { shown.contains($0.page.chapterId) ? $0 : nil }
        }
        // the page right above the screen keeps its image: going back up a little shows it at once
        if !reduced, let above = indexPath(before: first), let node = pageNode(at: above) {
            window.append(node)
        }
        // the pages beyond the ones of before, up to decodeExtraBytes decoded (the page above among them)
        var extraBytes = window.reduce(0) { $0 + decodedBytes(of: $1) }
        var count = 0
        var path: IndexPath? = first
        while let current = path {
            let startsWithin = !reduced && (layout.layoutAttributesForItem(at: current)?.frame.minY ?? .infinity) < limitY
            let asBefore = current <= last || count < max(0, pagesToPreload) + 2
            guard
                asBefore || (count < Self.decodeMaxPages && startsWithin && extraBytes < Self.decodeExtraBytes)
            else { break }
            if let node = pageNode(at: current) {
                window.append(node)
                if !asBefore {
                    extraBytes += decodedBytes(of: node)
                }
            }
            count += 1
            path = indexPath(after: current)
        }
        // the ones that left (and the ones that could not let go before: still on screen for Texture)
        let leaving = decodeWindow.allObjects + decodeLeaving.allObjects
        decodeWindow.removeAllObjects()
        decodeLeaving.removeAllObjects()
        for node in window {
            decodeWindow.add(node)
        }
        decodeWindowIDs.set(window)
        for node in leaving where !decodeWindow.contains(node) && !node.decodeDisallowed() {
            decodeLeaving.add(node)
        }
        for node in window {
            node.decodeAllowed()
        }
    }

    private var decodeWindowUpdateScheduled = false

    /// The bytes of the page's decoded image: its image's, or, not decoded yet, its ratio at the widest image
    /// decoded in this reader (at least the screen's width in pixels).
    private func decodedBytes(of node: ReaderWebtoonPageNode) -> Int {
        if let cgImage = node.image?.cgImage {
            return cgImage.bytesPerRow * cgImage.height
        }
        let width = max(widestImagePixels, collectionNode.bounds.width * (view.window?.screen.scale ?? 3))
        return Int(width * width * (node.ratio ?? ReaderWebtoonPageNode.defaultRatio) * 4)
    }

    /// A page got its decoded image: wider than the ones before, the pages to decode are counted again with it.
    func imageDecoded(_ node: ReaderWebtoonPageNode) {
        guard let width = node.image?.cgImage?.width, CGFloat(width) > widestImagePixels else { return }
        widestImagePixels = CGFloat(width)
        scheduleDecodeWindowUpdate()
    }

    /// The pages to decode follow the layout at the next turn of the main queue (once, however many passes).
    private func scheduleDecodeWindowUpdate() {
        guard !decodeWindowUpdateScheduled else { return }
        decodeWindowUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.decodeWindowUpdateScheduled = false
            self.updateDecodeWindow()
        }
    }

    /// Asks the «pages to preload» pages after the last one on screen, and two before the first one, to measure
    /// themselves before they show (SUWA-17 C). Once per change of the last page on screen.
    func measureAhead() {
        updateDecodeWindow()
        if let until = measureAheadPausedUntil {
            guard until <= Date() else { return }
            measureAheadPausedUntil = nil
        }
        guard
            let last = getCurrentPagePath(pos: .bottom) ?? getCurrentPagePath(),
            last != measuredAheadFrom
        else { return }
        measuredAheadFrom = last
        downloadAhead(from: last)
        let first = getCurrentPagePath(pos: .top) ?? last
        var paths: [IndexPath] = []
        var path = last
        for _ in 0..<max(1, pagesToPreload) {
            guard let next = indexPath(after: path) else { break }
            paths.append(next)
            path = next
        }
        path = first
        for _ in 0..<2 {
            guard let previous = indexPath(before: path) else { break }
            paths.append(previous)
            path = previous
        }
        let nodes = paths.compactMap { collectionNode.nodeForItem(at: $0) as? ReaderWebtoonPageNode }
        // the ones no longer wanted (left behind) stop measuring
        for node in measureWanted.allObjects where !nodes.contains(where: { $0 === node }) {
            node.cancelMeasureAhead()
        }
        measureWanted.removeAllObjects()
        for node in nodes {
            measureWanted.add(node)
        }
        measureWantedIDs.set(nodes)
        for node in nodes {
            node.measureAhead()
        }
    }

    /// The data of the `pagesToDownloadAhead` pages after `last` that come from the network (not downloaded, not from
    /// a source that processes its pages), to the disk cache; the ones that are no longer among them stop.
    private func downloadAhead(from last: IndexPath) {
        var wanted: [(url: URL, context: PageContext?)] = []
        if isInFront, viewModel.source?.features.processesPages != true {
            var path = last
            for _ in 0..<Self.pagesToDownloadAhead {
                guard let next = indexPath(after: path) else { break }
                path = next
                guard
                    let page = pages[safe: next.section]?[safe: next.item],
                    // a chapter shown (after another one is opened, the old pages are there until its pages come)
                    chapters.contains(where: { $0.key == page.chapterId }),
                    page.type == .imagePage,
                    page.zipURL == nil,
                    let string = page.imageURL,
                    let url = URL(string: string),
                    !url.isFileURL
                else { continue }
                wanted.append((url, page.context))
            }
        }
        let wantedURLs = Set(wanted.map(\.url))
        let leftBehind = prefetching.filter { !wantedURLs.contains($0.key) }
        if !leftBehind.isEmpty {
            pagePrefetcher.stopPrefetching(with: Array(leftBehind.values))
            for url in leftBehind.keys {
                prefetching[url] = nil
            }
        }
        let new = wanted.filter { prefetching[$0.url] == nil }
        guard !new.isEmpty else { return }
        let source = viewModel.source
        let generation = downloadAheadGeneration
        Task { @MainActor [weak self] in
            var requests: [URL: ImageRequest] = [:]
            for (url, context) in new {
                // the same request the page sends (the source's headers): its data is what the page finds on disk
                let urlRequest = if let source {
                    await source.getModifiedImageRequest(url: url, context: context)
                } else {
                    URLRequest(url: url)
                }
                requests[url] = ImageRequest(urlRequest: urlRequest)
            }
            guard let self, self.downloadAheadGeneration == generation else { return }
            for (url, request) in requests {
                self.prefetching[url] = request
            }
            self.pagePrefetcher.startPrefetching(with: Array(requests.values))
        }
    }

    /// Nothing more is downloaded ahead and what was going stops (another chapter, leaving the reader).
    private func stopDownloadingAhead() {
        downloadAheadGeneration += 1
        pagePrefetcher.stopPrefetching()
        prefetching = [:]
        // when the reader comes back, the next scroll asks again
        measuredAheadFrom = nil
    }

    private func indexPath(after path: IndexPath) -> IndexPath? {
        if path.item + 1 < (pages[safe: path.section]?.count ?? 0) {
            return IndexPath(item: path.item + 1, section: path.section)
        }
        var section = path.section + 1
        while section < pages.count {
            if !pages[section].isEmpty { return IndexPath(item: 0, section: section) }
            section += 1
        }
        return nil
    }

    private func indexPath(before path: IndexPath) -> IndexPath? {
        if path.item > 0 {
            return IndexPath(item: path.item - 1, section: path.section)
        }
        var section = path.section - 1
        while section >= 0 {
            if !pages[section].isEmpty { return IndexPath(item: pages[section].count - 1, section: section) }
            section -= 1
        }
        return nil
    }

    /// Put the collection node back into the full preload range.
    private func restorePreloadRange() {
        (collectionNode as ASRangeControllerUpdateRangeProtocol).updateCurrentRange(with: .full)
    }

    private func canTrimSection(at index: Int) -> Bool {
        guard
            chapters.count > maxRetainedChapters,
            pages.indices.contains(index),
            chapters.indices.contains(index),
            let layout = collectionNode.collectionViewLayout as? VerticalContentOffsetPreservingLayout
        else { return false }
        if let chapter, chapters.firstIndex(of: chapter) == index { return false }

        // test the section's frame against the viewport rather than sampling index paths
        guard
            !pages[index].isEmpty,
            let firstFrame = layout.layoutAttributesForItem(at: IndexPath(item: 0, section: index))?.frame,
            let lastFrame = layout.layoutAttributesForItem(at: IndexPath(item: pages[index].count - 1, section: index))?.frame,
            firstFrame.height > 0,
            lastFrame.height > 0
        else { return false }
        let visible = CGRect(origin: collectionNode.contentOffset, size: collectionNode.bounds.size)
        return lastFrame.maxY <= visible.minY || firstFrame.minY >= visible.maxY
    }

    private func setLiveTextButtonHidden(_ hidden: Bool) {
        collectionNode.visibleNodes.forEach {
            guard let pageNode = $0 as? ReaderWebtoonPageNode else { return }
            if hidden || delegate?.barsHidden == true {
                pageNode.setLiveTextHidden(true)
            } else {
                let scale = zoomView.scrollNode.view.zoomScale
                pageNode.setLiveTextHidden(scale != 1)
            }
        }
    }

    private func updateDoubleTapZoomSetting() {
        let language = chapter?.language ?? viewModel.source?.languages.first
        zoomView.doubleTapEnabled = !AppSettings.dictionary.isReaderDoubleTapDisabled(language: language)
    }
}

// MARK: - Auto Scroll
extension ReaderWebtoonViewController {
    func toggleAutoScroll() {
        if isAutoScrolling {
            stopAutoScroll()
        } else {
            startAutoScroll()
        }
    }

    func stopAutoScroll() {
        isAutoScrolling = false
        autoScrollPausedForUserInteraction = false
        autoScrollLastTimestamp = nil
        autoScrollDisplayLink?.invalidate()
        autoScrollDisplayLink = nil

        updateContentScrollingState()
    }

    private func startAutoScroll() {
        guard !isAutoScrolling else { return }
        completionWaitsForGesture = false
        noteScreenReach()

        isAutoScrolling = true
        resumeAutoScroll()

        let displayLink = CADisplayLink(target: self, selector: #selector(handleAutoScrollFrame(_:)))
        displayLink.add(to: .main, forMode: .common)
        autoScrollDisplayLink = displayLink

        updateContentScrollingState()
    }

    func pauseAutoScroll() {
        guard isAutoScrolling else { return }
        autoScrollPausedForUserInteraction = true
        autoScrollLastTimestamp = nil
        updateContentScrollingState()
    }

    func resumeAutoScroll() {
        guard isAutoScrolling else { return }
        autoScrollPausedForUserInteraction = false
        autoScrollLastTimestamp = nil
        updateContentScrollingState()
    }

    @objc private func handleAutoScrollPan(_ gesture: UIPanGestureRecognizer) {
        guard gesture.state == .began else { return }
        pauseAutoScroll()
    }

    @objc private func handleAutoScrollFrame(_ displayLink: CADisplayLink) {
        defer { autoScrollLastTimestamp = displayLink.timestamp }

        guard
            isAutoScrolling,
            !autoScrollPausedForUserInteraction,
            !isZooming,
            !isSliding,
            let previousTimestamp = autoScrollLastTimestamp
        else {
            return
        }

        restorePreloadRange()

        let speed = max(UserDefaults.standard.integer(forKey: "Reader.autoScrollSpeed"), 1)
        let distance = CGFloat(speed * 100) * CGFloat(displayLink.timestamp - previousTimestamp)
        let minimumY = -scrollView.adjustedContentInset.top
        let maximumY = max(
            minimumY,
            scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
        )
        let nextY = min(max(scrollView.contentOffset.y + distance, minimumY), maximumY)

        // the auto scroll moving the content down is the gesture the completion of the new chapter was waiting for (SUWA-41 R2-H1)
        if nextY > scrollView.contentOffset.y { completionWaitsForGesture = false }
        scrollView.setContentOffset(.init(x: scrollView.contentOffset.x, y: nextY), animated: false)

        if nextY >= maximumY {
            stopAutoScroll()

            if infinite {
                isScrolling = false
                checkInfiniteLoad()
            }
        }
    }

    private func updateContentScrollingState() {
        isContentScrolling =
            scrollView.isDragging
            || scrollView.isDecelerating
            || (isAutoScrolling && !autoScrollPausedForUserInteraction)
    }
}

// MARK: - Scroll View Delegate
extension ReaderWebtoonViewController {
    override func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        completionWaitsForGesture = false
        noteScreenReach()
        userIsScrolling = true
        turningPage = false
        super.scrollViewWillBeginDragging(scrollView)
        restorePreloadRange()
        pauseAutoScroll()
        setLiveTextButtonHidden(true)
        updateContentScrollingState()
    }

    // Update current page when scrolling
    override func scrollViewDidScroll(_ scrollView: UIScrollView) {
        super.scrollViewDidScroll(scrollView)

        isScrolling = true

        // ignore if page slider is being used
        guard !isSliding && !isZooming else { return }

        // The layout or the reader putting the screen on the anchor: in between, one scroll view has the new offset
        // and the other the old one, which, with the content above changed, is another place (another chapter). That is
        // not the user moving, also during a drag or a deceleration (SUWA-19 revisión, hallazgo 4: pages shrinking
        // above during a deceleration took the reader into the next chapter). The anchor's page is still told
        // A chapter put in or trimmed is the same: until its batch is applied the collection's sections are not the
        // arrays' (SUWA-39 A1)
        let changing = isChangingSections
        let placing = applyingAnchor || changing
            || (collectionNode.collectionViewLayout as? VerticalContentOffsetPreservingLayout)?.isPlacingTheScreen == true

        guard
            let chapter = chapter,
            let chapterIndex = chapters.firstIndex(of: chapter)
        else { return }

        // The user moving the content (dragging and its deceleration, the auto scroll, turning a page) moves the
        // anchor, with the app in front and a page in the middle of the screen (SUWA-17 H, SUWA-19); the content
        // moved by anything else (a layout pass, UIKit scaling the offset after a width change, the zoom's scroll
        // view putting back an old offset) goes back on it (D5)
        let movedByUser = !placing && (userIsScrolling || self.scrollView.isTracking || self.scrollView.isDragging
            || self.scrollView.isDecelerating || (isAutoScrolling && !autoScrollPausedForUserInteraction) || turningPage)
        let wasAt = anchorOffsetIntoChapter()
        if movedByUser {
            writeAnchorFromScreen()
        } else if !placing, !zoomView.isAnimatingZoom, applyAnchor() {
            return
        }
        let isAt = anchorOffsetIntoChapter()

        // the chapter is the anchor's: only the user moves it, so a layout never changes the chapter (SUWA-19)
        if infinite, !changing, let key = anchor?.chapterKey, let anchorIndex = chapters.firstIndex(where: { $0.key == key }) {
            if chapterIndex > 0 && anchorIndex < chapterIndex {
                movePreviousChapter()
                needsInfoRefresh = true
                pageReports.reset()
            } else if chapterIndex < chapters.count - 1 && anchorIndex > chapterIndex {
                moveNextChapter()
                needsInfoRefresh = true
                pageReports.reset()
            }
        }

        // up inside a chapter entered from below (SUWA-17 F3, G1): nothing is told; reading it going down is. Up
        // and down are the anchor's moves inside the chapter, not the offset's (a layout moves the offset: G2)
        let byDrag = !placing && (userIsScrolling || scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating)
        if
            byDrag,
            let wasAt,
            let isAt,
            wasAt.chapterKey == isAt.chapterKey,
            isAt.chapterKey == self.chapter?.key
        {
            let offset = isAt.offset
            let goingUp = isAt.offset < wasAt.offset
            let goingDown = isAt.offset > wasAt.offset
            let height = collectionNode.bounds.height
            if let entry = enteredFromBelowAt, goingUp, offset < entry - height / 2 {
                enteredFromBelowAt = nil
                wentUpInside = (entry, offset)
                delegate?.movedUpIntoChapter()
            } else if let inside = wentUpInside {
                if goingUp {
                    wentUpInside?.highest = min(inside.highest, offset)
                } else if goingDown, inside.entry - inside.highest >= height - 1 {
                    wentUpInside = nil
                    pageReports.reset()
                }
            }
        }

        // the screen goes down from the one of the first gesture: the page it is on is told again, because what was told
        // before (going up, or touching) did not count and the same page is not told twice (SUWA-41 M1, A2)
        if movedByUser, !screenWentDownTold, screenWentDownSinceTheFirstGesture {
            screenWentDownTold = true
            pageReports.reset()
        }

        // the page is the anchor's: the content moving without the user tells nothing (SUWA-19); with it, where in
        // the page (D12), also when only that changes, but not inside a chapter entered from below (F3, G1: what
        // counts there is the next page)
        if !changing, let page = anchorPage() {
            let position = positionToReport(page: page)
            if pageReports.shouldReport(page) {
                reportedPosition = position
                delegate?.setCurrentPage(page, position: position)
            } else if
                let position,
                position != reportedPosition,
                enteredFromBelowAt == nil,
                wentUpInside == nil
            {
                reportedPosition = position
                delegate?.setCurrentPage(page, position: position)
            }
        }
        if !changing {
            measureAhead()
        }
    }

    // disable slider movement while zooming
    // zooming sometimes causes page count to jitter between two pages
    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        isZooming = true
        stopAutoScroll()
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        isZooming = false
        writeAnchorFromScreen()
        scrollViewDidScroll(scrollView)
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        // Stop active scroll deceleration: the anchor is where the user was (SUWA-19; it is not taken here, so two
        // transitions one on top of the other keep the same one, as upstream #1116 wanted)
        let offset = scrollView.contentOffset
        scrollView.setContentOffset(offset, animated: false)
        collectionNode.contentOffset = offset
        // the deceleration is cut without scrollViewDidEndDecelerating: the user is not scrolling any more, or what
        // UIKit moves after the size change would be taken as the user's (hallazgo 8)
        userIsScrolling = false

        super.viewWillTransition(to: size, with: coordinator)

        coordinator.animate { [weak self] _ in
            guard let self else { return }

            let isPortrait = size.height >= size.width
            pillarboxLayoutState.setIsPortrait(isPortrait)

            self.collectionNode.invalidateCalculatedLayout()
            self.collectionNode.collectionViewLayout.invalidateLayout()
            self.zoomView.adjustContentSize()
        } completion: { [weak self] _ in
            guard let self else { return }

            // on the anchor against the final bounds, rather than relying on the collection view to have asked for a
            // target offset (it may not, or may ask before the size settles)
            collectionNode.view.layoutIfNeeded()
            zoomView.adjustContentSize()
            applyAnchor()
        }
    }
}

// MARK: - Context Menu
extension ReaderWebtoonViewController: UIContextMenuInteractionDelegate {
    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard
            case let point = interaction.location(in: collectionNode.view),
            let indexPath = collectionNode.indexPathForItem(at: point),
            let node = collectionNode.nodeForItem(at: indexPath) as? ReaderWebtoonPageNode,
            let image = node.imageNode.image,
            !AppSettings.dictionary.isReaderQuickActionsDisabled(language: node.page.language)
        else {
            return nil
        }
        // disable when live text highlighting is active
        if
            let imageAnalaysisInteraction = node.imageNode.imageAnalaysisInteraction,
            imageAnalaysisInteraction.selectableItemsHighlighted
        {
            return nil
        }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil, actionProvider: { [weak self] _ in
            guard let self else { return nil }

            let shareAction = UIAction(
                title: NSLocalizedString("SHARE"),
                image: UIImage(systemName: "square.and.arrow.up")
            ) { _ in
                let items = [image]
                let activityController = UIActivityViewController(activityItems: items, applicationActivities: nil)

                activityController.popoverPresentationController?.sourceView = self.view
                activityController.popoverPresentationController?.sourceRect = CGRect(origin: location, size: .zero)

                self.present(activityController, animated: true)
            }

            let saveToPhotosAction = UIAction(
                title: NSLocalizedString("SAVE_TO_PHOTOS"),
                image: UIImage(systemName: "square.and.arrow.down")
            ) { _ in
                image.saveToAlbum(viewController: self)
            }

            let reloadAction = UIAction(
                title: NSLocalizedString("RELOAD"),
                image: UIImage(systemName: "arrow.clockwise")
            ) { _ in
                Task { @MainActor in
                    await self.reloadPageImage(for: node)
                }
            }

            return UIMenu(title: "", children: [shareAction, saveToPhotosAction, reloadAction])
        })
    }

    /// Reloads the page image for the given webtoon page node
    @MainActor
    private func reloadPageImage(for node: ReaderWebtoonPageNode) async {
        let success = await node.reloadCurrentImage()
        if !success {
            // Show error feedback if reload failed
            showReloadError()
        }
    }

    /// Shows an error message when image reload fails
    private func showReloadError() {
        let alert = UIAlertController(
            title: NSLocalizedString("RELOAD_FAILED"),
            message: NSLocalizedString("RELOAD_FAILED_TEXT"),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: NSLocalizedString("OK"), style: .default))
        present(alert, animated: true)
    }
}

// MARK: - Dictionary Lookup
extension ReaderWebtoonViewController: ReaderDictionaryReader {
    func recognizedText(at point: CGPoint) -> TextRecognizer.Result? {
        let collectionPoint = view.convert(point, to: collectionNode.view)
        guard
            let indexPath = collectionNode.indexPathForItem(at: collectionPoint),
            let node = collectionNode.nodeForItem(at: indexPath) as? ReaderWebtoonPageNode,
            let image = node.image,
            let recognizer = node.textRecognizer,
            let imageView = node.imageNode.imageView
        else {
            return nil
        }

        let localPoint = collectionNode.view.convert(collectionPoint, to: imageView)
        guard imageView.bounds.contains(localPoint) else { return nil }

        if var result = recognizer.findText(at: localPoint, in: imageView, imageSize: image.size) {
            result.charRect = imageView.convert(result.charRect, to: view)
            result.charRects = result.charRects.map { imageView.convert($0, to: view) }
            return result
        }
        return nil
    }

    func setDictionaryOverlayTapHandler(_ handler: ((String, String, CGRect, [CGRect]) -> Void)?) {
        dictionaryOverlayTapHandler = handler
    }

    func setDictionaryOverlayInteractionMode(_ mode: DictionaryOverlayInteractionMode) {
        dictionaryOverlayInteractionMode = mode
        for case let cell as ReaderWebtoonPageNode in collectionNode.visibleNodes {
            cell.setDictionaryOverlayInteractionMode(mode)
        }
    }

    func dismissActiveDictionaryOverlay() -> Bool {
        for case let node as ReaderWebtoonPageNode in collectionNode.visibleNodes where node.dismissActiveDictionaryOverlay() {
            return true
        }
        return false
    }

    private func forwardDictionaryOverlayTap(
        text: String,
        contextText: String,
        rect: CGRect,
        charRects: [CGRect],
        from imageView: UIImageView
    ) {
        let rectInView = imageView.convert(rect, to: view)
        let rectsInView = charRects.map { imageView.convert($0, to: view) }
        dictionaryOverlayTapHandler?(text, contextText, rectInView, rectsInView)
    }

    private func bindDictionaryOverlayTap(to cell: ReaderWebtoonPageNode) {
        cell.setDictionaryOverlayInteractionMode(dictionaryOverlayInteractionMode)
        cell.onDictionaryOverlayTap = { [weak self, weak cell] text, contextText, rect, charRects in
            guard let self, let imageView = cell?.imageNode.imageView else { return }
            self.forwardDictionaryOverlayTap(text: text, contextText: contextText, rect: rect, charRects: charRects, from: imageView)
        }
    }
}

// MARK: - Infinite Scroll
extension ReaderWebtoonViewController {

    // check for infinite load when deceleration stops
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if UserDefaults.standard.bool(forKey: "Reader.hideBarsOnSwipe") {
            delegate?.hideBars()
        }

        guard !decelerate else {
            return
        }
        userIsScrolling = false
        setLiveTextButtonHidden(false)

        if infinite {
            isScrolling = false
            checkInfiniteLoad()
        }
        resumeAutoScroll()
        updateContentScrollingState()
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        userIsScrolling = false
        setLiveTextButtonHidden(false)
        if infinite {
            isScrolling = false
            checkInfiniteLoad()
        }
        resumeAutoScroll()
        updateContentScrollingState()
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        turningPage = false
        setLiveTextButtonHidden(false)
        if infinite {
            isScrolling = false
            checkInfiniteLoad()
        }
    }

    // check if at the top or bottom to append the next/prev chapter
    /// `completing`: false makes everything but the completion of the chapter (SUWA-41 M2, D2).
    func checkInfiniteLoad(completing: Bool = true) {
        // the sections are changing: what this looks at (the pages under the screen, the chapter's end) is not there
        // yet (SUWA-39 A1)
        guard !isChangingSections else { return }
        // `setChapter` is waiting for the pages of the new chapter: `chapters` has it, `pages` and the collection still
        // have the old chapter's, and what they say (its end on screen, its page count) is not the new chapter's
        // (SUWA-39 R3-H2). It is made again when the pages come.
        if let chapter, let chapterIndex = chapters.firstIndex(of: chapter), !sectionHolds(chapterAt: chapterIndex) {
            infiniteLoadSkipped = true
            return
        }
        // prepend previous chapter
        if !loadingPrevious {
            let topPath = getCurrentPagePath(pos: .top)
            if topPath == nil || (topPath?.section == 0 && topPath?.row == 0) {
                loadingPrevious = true
                // a load that comes back after `setChapter` was made for the chapters before: the indicator is no longer
                // its (SUWA-41 M3)
                let generation = sectionGeneration
                Task {
                    await prependPreviousChapter(generation: generation)
                    if generation == sectionGeneration {
                        loadingPrevious = false
                    }
                }
            }
        }
        // a missing path means the bottom of the screen is past the last page
        let bottomPath = getCurrentPagePath(pos: .bottom)

        // mark the current chapter completed at the end of its own section, which isn't
        // necessarily the last one now that the next chapter can be appended early
        if
            completing,
            !completionWaitsForGesture,
            let chapter,
            let chapterIndex = chapters.firstIndex(of: chapter),
            let chapterPages = pages[safe: chapterIndex],
            case let end = chapterEndOnScreen(chapterIndex: chapterIndex, chapterPages: chapterPages, bottomPath: bottomPath),
            ReaderCompletion.webtoonReachedEnd(
                totalPages: end.totalPages,
                transitionFullyVisible: end.transitionFullyVisible,
                nextChapterLoaded: chapterIndex < chapters.count - 1,
                inForeground: UIApplication.shared.applicationState != .background
            )
        {
            if delegate?.webtoonDescentAllowsCompletion() ?? true, !journaledEnds.contains(chapter.key) {
                journaledEnds.insert(chapter.key)
                CompletionJournal.record(
                    .init(sourceKey: viewModel.manga.sourceKey, mangaKey: viewModel.manga.key, chapterKey: chapter.key),
                    reason: "webtoon: transición final",
                    detail: "abajo \(bottomPath.map { "\($0.section)/\($0.item)" } ?? "fuera"), capítulo \(chapterIndex) de \(pages.count) "
                        + "con \(chapterPages.count), desplazamiento \(Int(collectionNode.contentOffset.y)), alto \(Int(collectionNode.bounds.height)), "
                        + "contenido \(Int(collectionNode.view.contentSize.height)), zoom \(scrollView.zoomScale), "
                        + "página visible \(end.maxVisiblePage ?? 0) de \(end.totalPages), transición entera \(end.transitionFullyVisible)"
                )
            }
            delegate?.setCompleted()
        }

        if !loadingNext {
            let lastSection = pages.count - 1
            let lastItem = (pages.last?.count ?? 0) - 1
            let atEnd = bottomPath == nil || (bottomPath?.section == lastSection && bottomPath?.item == lastItem)
            // append the next chapter before reaching the end, so its pages have time to load
            let withinPreloadRange = bottomPath?.section == lastSection
                && lastItem - (bottomPath?.item ?? lastItem) <= pagesToPreload

            if atEnd || withinPreloadRange {
                loadingNext = true
                // (SUWA-41 M3, as above)
                let generation = sectionGeneration
                Task {
                    await appendNextChapter(generation: generation)
                    if generation == sectionGeneration {
                        loadingNext = false
                    }
                }
            }
        }

        // a trim left for later (the user was touching when the chapter came in) is done when nothing is loading
        // (SUWA-39 A3)
        // (UIKit may still say it is dragging or decelerating when it tells the end of a scroll: `trimPendingSection`
        // looks again a turn later) (SUWA-39 R2-m1)
        if !loadingNext, !loadingPrevious, chapters.count > maxRetainedChapters {
            Task { @MainActor in
                await trimPendingSection()
            }
        }
    }

    /// The user has a finger on the content, or it is still moving after they let go (SUWA-39 A3).
    private var isUserTouching: Bool {
        if let isUserTouchingOverride {
            return isUserTouchingOverride()
        }
        return scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating
    }

    /// A change of the sections starts: from now on nobody moves the anchor, the chapter or the page (SUWA-39 A1).
    private func beginSectionChange() -> Int {
        sectionChanges += 1
        return sectionGeneration
    }

    /// The batch is applied and the screen is on the anchor: the scroll events are the user's again. A change of a
    /// generation before the current one (a chapter was opened since) no longer counts (SUWA-39 R2-m2).
    private func endSectionChange(_ generation: Int) {
        guard generation == sectionGeneration else { return }
        sectionChanges = max(0, sectionChanges - 1)
        // the page measured ahead and the decode window were counted on the sections of before
        measuredAheadFrom = nil
        // what was left for the end of the change (the chapters after the one that came in, the pages to measure) is
        // looked at now, if nobody is touching the content (SUWA-39 R2-m3, m6)
        if sectionChanges == 0, infinite, !isUserTouching {
            checkInfiniteLoad()
            measureAhead()
        }
    }

    /// Takes the section at `index` out: the arrays first, then the collection's batch. The caller holds the change
    /// of the sections (`beginSectionChange`).
    private func trimSection(at index: Int) async {
        chapters.remove(at: index)
        pages.remove(at: index)
        onSectionsMutated?()
        await sectionBatchGate?()
        await collectionNode.performBatch(animated: false) {
            collectionNode.deleteSections(IndexSet(integer: index))
        }
        collectionNode.view.layoutIfNeeded()
    }

    /// Both scroll views on the anchor, after the sections changed (SUWA-39 A1): the layout does it in its own pass;
    /// this is the one that makes sure, with the batch applied.
    private func putTheScreenBackOnTheAnchor() {
        collectionNode.view.layoutIfNeeded()
        applyAnchor()
        scrollView.contentOffset = collectionNode.contentOffset
        zoomView.adjustContentSize()
    }

    /// The window holds more chapters than it keeps because the user was touching when the trim was due: the one
    /// farthest from the one being read that is entirely off screen goes now, if nothing is touched or loading.
    private func trimPendingSection() async {
        guard
            !isChangingSections, !isUserTouching, !isZooming, !isSliding,
            !loadingNext, !loadingPrevious,
            chapters.count > maxRetainedChapters
        else { return }
        let current = chapter.flatMap { chapters.firstIndex(of: $0) } ?? 0
        let ends = [0, pages.count - 1].sorted { abs($0 - current) > abs($1 - current) }
        guard let index = ends.first(where: { canTrimSection(at: $0) }) else { return }
        let generation = beginSectionChange()
        defer { endSectionChange(generation) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setAnimationDuration(0)
        await trimSection(at: index)
        putTheScreenBackOnTheAnchor()
        CATransaction.commit()
    }

    /// What of the chapter is on screen: the page under the bottom edge, the last page visible and whether
    /// the transition after its last page is entirely on screen (SUWA-17).
    private func chapterEndOnScreen(
        chapterIndex: Int,
        chapterPages: [Page],
        bottomPath: IndexPath?
    // swiftlint:disable:next large_tuple
    ) -> (bottomEdgePage: Int?, maxVisiblePage: Int?, totalPages: Int, transitionFullyVisible: Bool) {
        let hasStartInfo = chapterPages.first?.type != .imagePage
        let hasEndInfo = chapterPages.last?.type != .imagePage
        let offset = hasStartInfo ? 0 : 1
        let totalPages = chapterPages.filter { $0.type == .imagePage }.count
        let visible = collectionNode.indexPathsForVisibleItems.filter { $0.section == chapterIndex }.map(\.item)
        let maxVisiblePage = visible.filter { chapterPages[safe: $0]?.type == .imagePage }.max().map { $0 + offset }
        let viewport = CGRect(origin: collectionNode.contentOffset, size: collectionNode.bounds.size)
        let transitionFrame = collectionNode.collectionViewLayout
            .layoutAttributesForItem(at: IndexPath(item: chapterPages.count - 1, section: chapterIndex))?.frame
        let transitionFullyVisible = hasEndInfo && visible.contains(chapterPages.count - 1)
            && transitionFrame.map { $0.height > 0 && $0.minY >= viewport.minY - 1 && $0.maxY <= viewport.maxY + 1 } ?? false
        let bottomEdgePage = bottomPath.map { $0.section == chapterIndex ? $0.item + offset : 0 }
        return (bottomEdgePage, maxVisiblePage, totalPages, transitionFullyVisible)
    }

    /// Prepend the previous chapter's pages
    /// `generation`: the stretch of chapters (`setChapter`) the load was asked for in; a load of a stretch before the
    /// current one puts nothing in (SUWA-41 M3, A9).
    func prependPreviousChapter(generation: Int? = nil) async {
        let loadGeneration = generation ?? sectionGeneration
        guard let prevChapter = delegate?.getPreviousChapter() else { return }
        guard !chapters.contains(prevChapter) else { return }
        await adjacentPreloadGate?()
        // hold our own reference
        let preloadedPages = await viewModel.preload(chapter: prevChapter)

        // check if pages failed to load
        if preloadedPages.isEmpty {
            return
        }
        // `setChapter` came while the pages were loading: the chapters are others, and this one goes in over pages that
        // are not its neighbors (SUWA-41 M3, A9)
        guard loadGeneration == sectionGeneration else { return }

        // wait until zooming and scrolling stops, and nobody is touching or changing the sections (SUWA-39 A1, A3)
        while isZooming || isScrolling || isUserTouching || isChangingSections {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if Task.isCancelled { return }
        }
        // the wait was long: the chapter may be in already, or no longer be the previous one (SUWA-39 R2-m4)
        guard loadGeneration == sectionGeneration, delegate?.getPreviousChapter() == prevChapter, !chapters.contains(prevChapter) else { return }
        // from here (no suspension since the wait) until the batch is applied: nobody moves the anchor
        let generation = beginSectionChange()
        defer { endSectionChange(generation) }

        var chapterPages = [Page(
            type: .prevInfoPage,
            sourceId: viewModel.source?.key ?? viewModel.manga.sourceKey,
            chapterId: prevChapter.key,
            index: -1
        )] + preloadedPages
        // A trimmed chapter may have owned the separator before the retained neighbor.
        if pages.first?.first?.type == .imagePage {
            chapterPages.append(Page(
                type: .nextInfoPage,
                sourceId: viewModel.source?.key ?? viewModel.manga.sourceKey,
                chapterId: prevChapter.key,
                index: -2
            ))
        }
        chapters.insert(prevChapter, at: 0)
        pages.insert(chapterPages, at: 0)
        onSectionsMutated?()
        await sectionBatchGate?()

        // disable animations and adjust offset before re-enabling (the layout keeps the anchor: SUWA-19)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setAnimationDuration(0)
        await collectionNode.performBatch(animated: false) {
            collectionNode.insertSections(IndexSet(integer: 0))
        }

        // settle the insert's offset adjustment before the trim changes the content size
        collectionNode.view.layoutIfNeeded()

        // trim the newest section once the window is full, unless the user touches the content right now: it is left
        // for the next end of a scroll (SUWA-39 A3)
        let trimIndex = pages.count - 1
        if !loadingNext, !isUserTouching, canTrimSection(at: trimIndex) {
            await trimSection(at: trimIndex)
        }

        putTheScreenBackOnTheAnchor()
        CATransaction.commit()
    }

    /// Append the next chapter's pages
    func appendNextChapter(generation: Int? = nil) async {
        let loadGeneration = generation ?? sectionGeneration
        guard let nextChapter = delegate?.getNextChapter() else { return }
        guard !chapters.contains(nextChapter) else { return }
        await adjacentPreloadGate?()
        let preloadedPages = await viewModel.preload(chapter: nextChapter)

        // check if pages failed to load
        if preloadedPages.isEmpty {
            return
        }
        // (SUWA-41 M3, A9, as in `prependPreviousChapter`)
        guard loadGeneration == sectionGeneration else { return }

        // wait until zooming and scrolling stops, and nobody is touching or changing the sections (SUWA-39 A1, A3)
        while isZooming || isScrolling || isUserTouching || isChangingSections {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if Task.isCancelled { return }
        }
        // the wait was long: the chapter may be in already, or no longer be the next one (SUWA-39 R2-m4)
        guard loadGeneration == sectionGeneration, delegate?.getNextChapter() == nextChapter, !chapters.contains(nextChapter) else { return }
        // from here (no suspension since the wait) until the batch is applied: nobody moves the anchor
        let generation = beginSectionChange()
        defer { endSectionChange(generation) }

        var chapterPages = preloadedPages + [Page(
            type: .nextInfoPage,
            sourceId: viewModel.source?.key ?? viewModel.manga.sourceKey,
            chapterId: nextChapter.id,
            index: -2
        )]
        // A trimmed chapter may have owned the separator after the retained neighbor.
        if pages.last?.last?.type == .imagePage {
            chapterPages.insert(Page(
                type: .prevInfoPage,
                sourceId: viewModel.source?.key ?? viewModel.manga.sourceKey,
                chapterId: nextChapter.key,
                index: -1
            ), at: 0)
        }
        chapters.append(nextChapter)
        pages.append(chapterPages)
        onSectionsMutated?()
        await sectionBatchGate?()

        // disable animations and adjust offset before re-enabling
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setAnimationDuration(0)
        await collectionNode.performBatch(animated: false) {
            collectionNode.insertSections(IndexSet(integer: pages.count - 1))
        }

        collectionNode.view.layoutIfNeeded()

        // the user touching the content right now: the trim is left for the next end of a scroll (SUWA-39 A3)
        if !loadingPrevious, !isUserTouching, canTrimSection(at: 0) {
            // the anchor is by chapter: its section index changing moves nothing (SUWA-19), and nobody moves it
            // while the batch is not applied (SUWA-39 A1)
            await trimSection(at: 0)
        }

        putTheScreenBackOnTheAnchor()
        CATransaction.commit()
    }

    /// Switch current chapter to previous
    func movePreviousChapter() {
        guard
            let currChapter = chapter,
            let chapterIndex = chapters.firstIndex(of: currChapter),
            let chapter = chapters[safe: chapterIndex - 1],
            let pages = pages[safe: chapterIndex - 1]
        else { return }
        self.chapter = chapter
        updateDoubleTapZoomSetting()
        delegate?.setChapter(chapter)
        delegate?.setPages(pages.filter({ $0.type == .imagePage }))
        viewModel.setPages(chapter: chapter, pages: pages)
        enteredFromBelowAt = anchorOffsetIntoChapter().flatMap { $0.chapterKey == chapter.key ? $0.offset : nil }
        wentUpInside = nil
    }

    /// The app going out of front and coming back (SUWA-17 H). Out of front, iPadOS lays the app out again at
    /// other sizes (the app switcher, Stage Manager, a window) and the anchor does not move (only the user moves
    /// it, with the app in front): back in front, the screen is put on it (SUWA-19).
    func appActivityChanged(active: Bool) {
        guard active else { return }
        collectionNode.view.layoutIfNeeded()
        applyAnchor()
    }

    /// Puts the screen (both scroll views) where the anchor goes with the layout as it is. False if it was there
    /// already or there is no anchor to put it on.
    @discardableResult
    func applyAnchor() -> Bool {
        guard
            !applyingAnchor,
            let layout = collectionNode.collectionViewLayout as? VerticalContentOffsetPreservingLayout,
            let target = layout.anchorOffset()
        else { return false }
        guard abs(target.y - collectionNode.contentOffset.y) > 0.5 || abs(target.y - scrollView.contentOffset.y) > 0.5 else {
            return false
        }
        applyingAnchor = true
        defer { applyingAnchor = false }
        zoomView.adjustContentSize()
        let offset = CGPoint(x: scrollView.contentOffset.x, y: target.y)
        scrollView.setContentOffset(offset, animated: false)
        collectionNode.contentOffset = offset
        return true
    }

    /// How far the top of the screen is into the anchor's chapter when the screen is on the anchor, with the
    /// layout as it is (SUWA-19; before, the screen's own offset into the current chapter).
    private func anchorOffsetIntoChapter() -> (chapterKey: String, offset: CGFloat)? {
        guard
            let anchor,
            let section = chapters.firstIndex(where: { $0.key == anchor.chapterKey }),
            let top = collectionNode.collectionViewLayout.layoutAttributesForItem(at: IndexPath(item: 0, section: section))?.frame.minY,
            let frame = collectionNode.collectionViewLayout.layoutAttributesForItem(at: IndexPath(item: anchor.item, section: section))?.frame
        else { return nil }
        let point = frame.minY + frame.height * anchor.fraction
        return (anchor.chapterKey, point - anchor.screenFraction * collectionNode.bounds.height - top)
    }

    /// Switch current chapter to next
    func moveNextChapter() {
        guard
            let currChapter = chapter,
            let chapterIndex = chapters.firstIndex(of: currChapter),
            let chapter = chapters[safe: chapterIndex + 1],
            let pages = pages[safe: chapterIndex + 1]
        else { return }
        self.chapter = chapter
        updateDoubleTapZoomSetting()
        delegate?.setChapter(chapter)
        delegate?.setPages(pages.filter({ $0.type == .imagePage }))
        viewModel.setPages(chapter: chapter, pages: pages)
        enteredFromBelowAt = nil
        wentUpInside = nil
    }

    /// Refresh info page chapter info
    func refreshInfoPages() {
        let paths = pages.enumerated().flatMap { section, pages in
            pages.enumerated().compactMap { item, page in
                if page.type != .imagePage {
                    return IndexPath(item: item, section: section)
                } else {
                    return nil
                }
            }
        }
        collectionNode.performBatchUpdates {
            collectionNode.reloadItems(at: paths)
        } completion: { finished in
            if finished {
                Task { @MainActor in
                    self.zoomView.adjustContentSize()
                }
            }
        }
    }
}

// MARK: - Reader Delegate
extension ReaderWebtoonViewController: ReaderReaderDelegate {
    /// Only what lacks: what a filter hides is not said here (SUWA-51 D27).
    private func missingChapters(from: AidokuRunner.Chapter, to: AidokuRunner.Chapter?) -> ChapterGaps.Gap? {
        guard let to, case let .missing(gap) = delegate?.chapterNotice(from: from, to: to) else { return nil }
        return gap
    }

    func chapterCatalogLoaded() {
        // the ones being made now have looked already
        collectionNode.onDidFinishProcessingUpdates { [weak self] in
            guard let self else { return }
            for section in 0..<collectionNode.numberOfSections {
                for item in Set([0, collectionNode.numberOfItems(inSection: section) - 1]) where item >= 0 {
                    guard let node = collectionNode.nodeForItem(at: .init(item: item, section: section)) as? ReaderWebtoonTransitionNode
                    else { continue }
                    node.setGap(missingChapters(from: node.transition.from, to: node.transition.to))
                }
            }
        }
    }

    func moveLeft() {
        completionWaitsForGesture = false
        noteScreenReach()
        let offset = CGPoint(
            x: collectionNode.contentOffset.x,
            y: max(
                0,
                collectionNode.contentOffset.y - collectionNode.bounds.height * 2/3
            )
        )
        let animated = UserDefaults.standard.bool(forKey: "Reader.animatePageTransitions")
        turningPage = offset != scrollView.contentOffset
        scrollView.setContentOffset(offset, animated: animated)
        if !animated {
            turningPage = false
        }
    }

    func moveRight() {
        completionWaitsForGesture = false
        noteScreenReach()
        let offset = CGPoint(
            x: collectionNode.contentOffset.x,
            y: min(
                scrollView.contentSize.height - scrollView.bounds.height,
                collectionNode.contentOffset.y + collectionNode.bounds.height * 2/3
            )
        )
        let animated = UserDefaults.standard.bool(forKey: "Reader.animatePageTransitions")
        turningPage = offset != scrollView.contentOffset
        scrollView.setContentOffset(offset, animated: animated)
        if !animated {
            turningPage = false
        }
    }

    func sliderMoved(value: CGFloat) {
        completionWaitsForGesture = false
        isSliding = true

        // get slider area
        guard
            let chapter = chapter,
            let chapterIndex = chapters.firstIndex(of: chapter),
            let layout = self.collectionNode.collectionViewLayout as? VerticalContentOffsetPreservingLayout,
            let currentPages = pages[safe: chapterIndex]
        else { return }

        var offset: CGFloat = 0
        for idx in 0..<chapterIndex {
            offset += layout.getHeightFor(section: idx)
        }

        let hasStartInfo = currentPages.first?.type != .imagePage
        let hasEndInfo = currentPages.last?.type != .imagePage

        if hasStartInfo {
            offset += layout.getHeightFor(section: chapterIndex, range: 0..<1)
        }

        let height = max(
            0,
            layout.getHeightFor(
                section: chapterIndex,
                range: (hasStartInfo ? 1 : 0)..<currentPages.count - (hasEndInfo ? 1 : 0)
            ) - collectionNode.bounds.height
        )

        scrollView.setContentOffset(
            CGPoint(x: collectionNode.contentOffset.x, y: offset + height * value),
            animated: false
        )

        // the slider is the user moving (SUWA-19)
        writeAnchorFromScreen()
        let page = getCurrentPage()
        delegate?.displayPage(page)
    }

    func sliderStopped(value: CGFloat) {
        isSliding = false
        writeAnchorFromScreen()
        scrollViewDidScroll(collectionNode.view)
        // what shows where the slider dropped the user counts as reached (SUWA-39 R2-I1)
        noteScreenReach(force: true)
    }

    func setChapter(_ chapter: AidokuRunner.Chapter, startPage: Int) {
        // the pages of the chapters shown stop loading and being measured (SUWA-17 E2)
        for (section, sectionPages) in pages.enumerated() {
            for item in sectionPages.indices {
                (collectionNode.nodeForItem(at: IndexPath(item: item, section: section)) as? ReaderWebtoonPageNode)?.stopLoading()
            }
        }
        decodeWindow.removeAllObjects()
        decodeLeaving.removeAllObjects()
        decodeWindowIDs.set([])
        measureWanted.removeAllObjects()
        measureWantedIDs.set([])
        // and the data of its pages coming (SUWA-29 F1): the next chapter's pages may never come to take their place
        stopDownloadingAhead()
        // a change of the sections that was going on (a batch that does not come back) is of the chapters before: the
        // ones that count now start from here (SUWA-39 R2-m2)
        sectionGeneration += 1
        sectionChanges = 0
        // the loads of the chapters before that never came back no longer hold the reader (SUWA-39 R3-H3)
        loadingNext = false
        loadingPrevious = false
        screenReachPending = false
        screenGapAtTheFirstGesture = nil
        screenWentDownTold = false
        infiniteLoadSkipped = false
        completionWaitsForGesture = false
        self.chapter = chapter
        // a new chapter: its first page is reported even if it has the number the last one had
        pageReports.reset()
        enteredFromBelowAt = nil
        wentUpInside = nil
        anchor = nil
        anchorIsTheUsers = false
        reportedPosition = nil
        let openingFraction = openingFraction
        self.openingFraction = nil
        updateDoubleTapZoomSetting()
        chapters = [chapter]

        Task {
            await pagesLoadGate?()
            guard await viewModel.loadPages(chapter: chapter) else { return }
            delegate?.setPages(viewModel.pages)
            if viewModel.pages.isEmpty {
                pages = []
                await collectionNode.reloadData()
                return
            }
            let sourceId = viewModel.source?.key ?? viewModel.manga.sourceKey
            pages = [[
                Page(
                    type: .prevInfoPage,
                    sourceId: sourceId,
                    chapterId: chapter.key,
                    index: -1
                )
            ] + viewModel.pages + [
                Page(
                    type: .nextInfoPage,
                    sourceId: sourceId,
                    chapterId: chapter.key,
                    index: -2
                )
            ]]

            var startPage = startPage
            if startPage < 1 {
                startPage = 1
            } else if startPage > viewModel.pages.count {
                startPage = viewModel.pages.count
            }

            // the top of the page it opens at, at the top of the screen (SUWA-19 D4); with a saved fraction, that
            // point of the page in the middle of the screen (D12)
            anchor = if let openingFraction {
                ReadingAnchor(chapterKey: chapter.key, item: startPage, fraction: CGFloat(openingFraction), screenFraction: 0.5, measured: true)
            } else {
                ReadingAnchor(chapterKey: chapter.key, item: startPage, fraction: 0, screenFraction: 0, measured: true)
            }
            await collectionNode.reloadData()
            zoomView.adjustContentSize()

            // scroll to first page
            collectionNode.scrollToItem(
                at: IndexPath(row: startPage, section: 0),
                at: .top,
                animated: false
            )
            scrollView.contentOffset = collectionNode.contentOffset
            if openingFraction != nil {
                applyAnchor()
            }
            // the screen it opened at is the one the user was looking at until they move: its pages count (SUWA-39 R2-I1)
            screenReachPending = true
            // the check of the end that the old pages made impossible is made now (SUWA-39 R3-H2)
            if infiniteLoadSkipped {
                infiniteLoadSkipped = false
                // the end of the scroll or the tap that was skipped was on the chapter before: it still adds and trims, but
                // nothing completes this chapter until the user does something on it (SUWA-41 M2)
                // (an auto scroll already going is that gesture, as starting one is: SUWA-41 H3)
                completionWaitsForGesture = !(isAutoScrolling && !autoScrollPausedForUserInteraction)
                if infinite, !isChangingSections, !isUserTouching {
                    checkInfiniteLoad(completing: false)
                }
            }
        }
    }
}

// MARK: - Collection View Delegate
extension ReaderWebtoonViewController: ASCollectionDelegate {

    // The pages after the screen are measured as soon as the first ones show (opening, a new chapter)
    func collectionNode(_ collectionNode: ASCollectionNode, willDisplayItemWith node: ASCellNode) {
        measureAhead()
    }

    // Refresh info pages after they move off screen
    func collectionNode(_ collectionNode: ASCollectionNode, didEndDisplayingItemWith node: ASCellNode) {
        guard needsInfoRefresh else { return }
        if node is ReaderWebtoonTransitionNode {
            needsInfoRefresh = false
            refreshInfoPages()
        }
    }
}

// MARK: - Data Source
extension ReaderWebtoonViewController: ASCollectionDataSource {

    func numberOfSections(in collectionNode: ASCollectionNode) -> Int {
        pages.count
    }

    func collectionNode(
        _ collectionNode: ASCollectionNode,
        numberOfItemsInSection section: Int
    ) -> Int {
        pages[section].count
    }

    func collectionNode(
        _ collectionNode: ASCollectionNode,
        nodeBlockForItemAt indexPath: IndexPath
    ) -> ASCellNodeBlock {
        guard let chapter else { return { ASCellNode() } }
        var page = pages[indexPath.section][indexPath.item]
        if page.type == .imagePage {
            // image page
            let imageSettings = ReaderWebtoonPageNode.ImageSettings.current
            return { [weak self] in
                guard
                    let self,
                    let temporaryPageStore = self.viewModel.temporaryPageStore
                else {
                    return ASCellNode()
                }
                let cell = ReaderWebtoonPageNode(
                    source: self.viewModel.source,
                    page: page,
                    temporaryPageStore: temporaryPageStore,
                    pillarboxLayoutState: self.pillarboxLayoutState,
                    imageSettings: imageSettings
                )
                cell.delegate = self
                self.bindDictionaryOverlayTap(to: cell)
                return cell
            }
        } else {
            // transition page
            let chapterIndex = chapters.firstIndex(of: chapter) ?? 0

            // determine page type
            if (indexPath.section == chapterIndex && indexPath.item == 0)
                || (indexPath.section == chapterIndex - 1 && indexPath.item > 0) {
                page.type = .prevInfoPage
            } else {
                page.type = .nextInfoPage
            }

            let to = page.type == .prevInfoPage
                ? self.delegate?.getPreviousChapter()
                : self.delegate?.getNextChapter()
            let gap = missingChapters(from: chapter, to: to)
            return {
                ReaderWebtoonTransitionNode(
                    transition: .init(
                        type: page.type == .prevInfoPage ? .prev : .next,
                        from: chapter,
                        to: to,
                        gap: gap
                    ),
                    pillarboxLayoutState: self.pillarboxLayoutState
                )
            }
        }
    }
}

/// The pages of the webtoon reader that may hold a decoded image now (SUWA-17 E1), asked by the pages from their
/// own callbacks.
final class ReaderDecodeWindow: @unchecked Sendable {
    private let lock = NSLock()
    private var nodes: Set<ObjectIdentifier> = []

    func contains(_ node: AnyObject) -> Bool {
        lock.withLock { nodes.contains(ObjectIdentifier(node)) }
    }

    func set(_ nodes: [AnyObject]) {
        let ids = Set(nodes.map { ObjectIdentifier($0) })
        lock.withLock { self.nodes = ids }
    }
}
