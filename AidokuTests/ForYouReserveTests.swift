//
//  ForYouReserveTests.swift
//  AidokuTests
//
//  SUWA-45 point 2: «Para ti» joins the list and the reserve (D3, R2), hides what is discarded when drawing
//  (R11), and reads everything again in a single query when more than 60 s have passed (R7, R8).
//

import AidokuRunner
import Foundation
import Testing
import UIKit

@testable import Aidoku

extension RecsFixture {
    /// «Para ti» in one query: list, reserve, state and the discards (R7). `nil` leaves the alias out, as an
    /// old service or a server that doesn't answer it.
    static func forYouAnswer(recs: String?, reserva: String?, estado: String?, discards: [(String, String)]?) -> Data {
        func nodes(_ key: String, _ value: String?) -> String {
            value.map { #"{"nodes":[{"key":"\#(key)","value":\#(quoted($0))}]}"# } ?? #"{"nodes":[]}"#
        }
        var fields = [
            #""recs":\#(nodes(SuwayomiRecs.forYouKey, recs))"#,
            #""reserva":\#(nodes(SuwayomiRecs.reserveKey, reserva))"#,
            #""estado":\#(nodes(SuwayomiRecs.statusKey, estado))"#
        ]
        if let discards {
            let items = discards.map { #"{"key":"\#($0.0)","value":\#(quoted($0.1))}"# }.joined(separator: ",")
            fields.append(#""descartes":{"nodes":[\#(items)]}"#)
        }
        return Data(#"{"data":{\#(fields.joined(separator: ","))}}"#.utf8)
    }
}

private final class TestClock: @unchecked Sendable {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
}

private let sameAt = "2026-12-21T01:11:32+01:00"

@MainActor
@Suite(.serialized) struct ForYouReserveTests {
    let key = "suwayomi.recs-r2"
    let server = SuwayomiFakeServer()

    private func entry(_ id: Int, _ title: String? = nil) -> SuwayomiRecs.Entry {
        .init(
            mangaId: id, sourceKey: "\(key).\(RecsFixture.olympus)", title: title ?? "Manga \(id)", cover: nil,
            reason: "r", sourceName: "Olympus"
        )
    }

    private func respond(
        list: [Int] = [1645, 291],
        reserve: [Int]? = [500, 501],
        reserveAt: String = sameAt,
        discards: [(String, String)]? = []
    ) {
        func items(_ ids: [Int]) -> [(Int, String, String)] {
            ids.map { ($0, RecsFixture.olympus, "r\($0)") }
        }
        server.respond("SuwaRecsForYou", .success(RecsFixture.forYouAnswer(
            recs: RecsFixture.list(at: sameAt, items(list)),
            reserva: reserve.map { RecsFixture.list(at: reserveAt, items($0)) },
            estado: RecsFixture.status(ok: true),
            discards: discards
        )))
        let ids = list + (reserve ?? [])
        server.respond("SuwaRecsMangas", .success(RecsFixture.mangasAnswer(ids.map {
            .init($0, "Manga \($0)", RecsFixture.olympus, false)
        })))
    }

    private func reader(log: SuwayomiRequestLog? = nil) -> SuwayomiRecsReader {
        RecsFixture.setServer(key)
        return SuwayomiRecsReader(parentKey: key, transport: log.map { $0.recording(server.transport) } ?? server.transport)
    }

    // MARK: Reader

    @Test func theReserveOfTheSameNightIsResolvedWithTheListInOneQuery() async throws {
        defer { RecsFixture.clearServer(key) }
        respond()
        let read = try await reader().forYouRead()
        #expect(read.result.entries.map(\.mangaId) == [1645, 291])
        #expect(read.result.reserve.map(\.mangaId) == [500, 501])
        #expect(read.result.reservePublished)
        #expect(server.count("SuwaRecsForYou") == 1)
        #expect(server.count("SuwaRecsMangas") == 1)
        #expect(server.variables("SuwaRecsMangas").first?["ids"] as? [Int] == [1645, 291, 500, 501])
    }

    @Test func aReserveOfAnotherNightIsIgnored() async throws {
        defer { RecsFixture.clearServer(key) }
        respond(reserveAt: "2026-12-20T01:11:32+01:00")
        let read = try await reader().forYouRead()
        #expect(read.result.reserve.isEmpty)
        #expect(!read.result.reservePublished)
        #expect(server.variables("SuwaRecsMangas").first?["ids"] as? [Int] == [1645, 291])
    }

    /// Characterization: a service without reserve (the old one) behaves as before.
    @Test func withoutReserveItIsTheListAlone() async throws {
        defer { RecsFixture.clearServer(key) }
        respond(reserve: nil, discards: nil)
        let read = try await reader().forYouRead()
        #expect(read.result.entries.map(\.mangaId) == [1645, 291])
        #expect(read.result.reserve.isEmpty)
        #expect(!read.result.reservePublished)
        #expect(read.discards == nil)
    }

    @Test func theDiscardsComeInTheSameQueryAndNothingIsWritten() async throws {
        defer { RecsFixture.clearServer(key) }
        respond(discards: [(DiscardFixture.key291, DiscardFixture.value()), ("suwa.recs.no.v1.7", "roto")])
        let log = SuwayomiRequestLog()
        let read = try await reader(log: log).forYouRead()
        #expect(read.discards?.map(\.mangaId) == [291, 7])
        #expect(server.count("SuwaRecsForYou") == 1)
        let documents = RecsFixture.documents(log)
        #expect(documents.count == 2)
        #expect(documents.allSatisfy { $0.hasPrefix("query ") })
        #expect(documents.first?.contains(SuwayomiDiscardCodec.prefix) == true)
        #expect(documents.first?.contains(SuwayomiRecs.reserveKey) == true)
    }

    @Test func discardsThatCouldNotBeReadAreNilNotEmpty() async throws {
        defer { RecsFixture.clearServer(key) }
        respond(discards: nil)
        let read = try await reader().forYouRead()
        #expect(read.discards == nil)
        #expect(read.result.entries.count == 2)
        // the whole answer with errors is a failure (A3), not an empty list
        server.respond("SuwaRecsForYou", .success(DiscardFixture.errors))
        await #expect(throws: (any Error).self) { _ = try await reader().forYouRead() }
    }

    @Test func anAnswerWithErrorsKeepsTheListOnScreenAndTheCopy() async throws {
        defer { RecsFixture.clearServer(key) }
        respond()
        let clock = TestClock()
        let cache = SuwayomiRecsCache(directory: nil)
        let viewModel = model(clock: clock, cache: cache)
        await viewModel.refreshIfNeeded()
        let before = shownIds(viewModel)
        #expect(before == [1645, 291, 500, 501])
        for answer in [DiscardFixture.errors, Data(#"{"data":null}"#.utf8)] {
            server.respond("SuwaRecsForYou", .success(answer))
            clock.now += 61
            await viewModel.refreshIfNeeded()
            #expect(shownIds(viewModel) == before)
            #expect(viewModel.state != .empty)
        }
        // only the titles query fails
        respond()
        server.respond("SuwaRecsMangas", .success(DiscardFixture.errors))
        clock.now += 61
        await viewModel.refreshIfNeeded()
        #expect(shownIds(viewModel) == before)
        let stored: SuwayomiRecs.ForYouResult? = await cache.memory("\(key)|for-you")
        #expect(stored?.entries.map(\.mangaId) == [1645, 291])
        #expect(stored?.reserve.map(\.mangaId) == [500, 501])
    }

    // MARK: A11 · what makes it read again

    @Test func theTriggersAreTheAppComingBackAndTheTabShown() {
        #expect(ForYouRefreshTriggers.names.contains(UIApplication.didBecomeActiveNotification))
        #expect(ForYouRefreshTriggers.names.contains(.forYouTabShown))
    }

    @Test func theNotificationsReadAgainOnlyAfterSixtySeconds() async throws {
        defer { RecsFixture.clearServer(key) }
        respond()
        let clock = TestClock()
        let center = NotificationCenter()
        let viewModel = model(clock: clock)
        await viewModel.refreshIfNeeded()
        viewModel.startObserving(center: center)
        viewModel.startObserving(center: center) // twice: still one subscription
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        center.post(name: .forYouTabShown, object: nil)
        // the two notices inside the 60 s are dealt with BEFORE the clock moves (B5)
        try await eventually("both notices were dealt with") { viewModel.triggersHandled == 2 }
        #expect(server.count("SuwaRecsForYou") == 1)
        respond(list: [700], reserve: [])
        clock.now += 61
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        try await eventually("the app coming back read again") { server.count("SuwaRecsForYou") == 2 }
        // the two notices inside the 60 s read nothing: the first read plus this one are all there is
        try await eventually("the new list is shown") { shownIds(viewModel) == [700] }
        respond(list: [800], reserve: [])
        clock.now += 61
        center.post(name: .forYouTabShown, object: nil)
        try await eventually("the tab shown read again") { shownIds(viewModel) == [800] }
        #expect(server.count("SuwaRecsForYou") == 3)
    }

    /// The view appearing again (a manga page closed) calls the same function: inside 60 s nothing, after it reads.
    @Test func comingBackFromAMangaPageFollowsTheSixtySecondRule() async {
        defer { RecsFixture.clearServer(key) }
        respond()
        let clock = TestClock()
        let viewModel = model(clock: clock)
        await viewModel.refreshIfNeeded()
        clock.now += 30
        await viewModel.refreshIfNeeded()
        #expect(server.count("SuwaRecsForYou") == 1)
        clock.now += 31
        await viewModel.refreshIfNeeded()
        #expect(server.count("SuwaRecsForYou") == 2)
    }

    /// R8 by behaviour (B5): choosing «Para ti» in Explorar announces it. The real screen is loaded and its tab
    /// control driven, as a finger would.
    @Test func choosingTheForYouTabInExplorarAnnouncesIt() throws {
        let browse = BrowseViewController()
        browse.loadViewIfNeeded()
        func controls(_ view: UIView) -> [UISegmentedControl] {
            (view as? UISegmentedControl).map { [$0] } ?? view.subviews.flatMap(controls)
        }
        let tabs = try #require(controls(browse.view).first)
        let heard = EventCounter()
        let token = NotificationCenter.default.addObserver(forName: .forYouTabShown, object: nil, queue: nil) { _ in heard.increment() }
        defer { NotificationCenter.default.removeObserver(token) }
        tabs.selectedSegmentIndex = BrowseTab.sources.rawValue
        tabs.sendActions(for: .valueChanged)
        #expect(heard.count == 0) // another tab: nothing
        tabs.selectedSegmentIndex = BrowseTab.forYou.rawValue
        tabs.sendActions(for: .valueChanged)
        #expect(heard.count == 1)
    }

    // MARK: Joining list and reserve

    @Test func theReserveFollowsTheListWithoutRepeatsAndTheFirstTwentyAreShown() {
        let list = (1...20).map { entry($0) }
        let reserve = [entry(5), entry(21), entry(22), entry(23)]
        let result = SuwayomiRecs.ForYouResult(at: "a", entries: list, status: nil, reserve: reserve, reservePublished: true)
        #expect(SuwayomiRecs.visible(result, isHidden: { _ in false }).map(\.mangaId) == Array(1...20))
        // two discarded: the next ones of the reserve come in at the end of the list, its repeat does not
        let hidden: Set<Int> = [3, 10]
        #expect(SuwayomiRecs.visible(result, isHidden: { hidden.contains($0.mangaId) }).map(\.mangaId)
            == Array(1...20).filter { !hidden.contains($0) } + [21, 22])
    }

    @Test func aDiscardedOneInTheReserveNeverComesIn() {
        let result = SuwayomiRecs.ForYouResult(
            at: "a", entries: [entry(1), entry(2)], status: nil, reserve: [entry(3), entry(4)], reservePublished: true
        )
        #expect(SuwayomiRecs.visible(result, isHidden: { $0.mangaId == 3 }, limit: 2).map(\.mangaId) == [1, 2])
        #expect(SuwayomiRecs.visible(result, isHidden: { $0.mangaId == 1 || $0.mangaId == 3 }, limit: 2).map(\.mangaId) == [2, 4])
    }

    // MARK: The view model

    private func model(clock: TestClock = TestClock(), store: SuwayomiDiscardStore? = nil, cache: SuwayomiRecsCache = .init(directory: nil)) -> ForYouViewModel {
        RecsFixture.setServer(key)
        let store = store ?? SuwayomiDiscardStore(parentKey: key, transport: server.transport)
        return ForYouViewModel(
            connection: { [key] in key }, cache: cache, transport: server.transport,
            clock: { clock.now }, storeFor: { _ in store }
        )
    }

    /// Discards `id` against the fake server, which echoes the key of that manga.
    private func discard(_ id: Int, in store: SuwayomiDiscardStore) async {
        server.respond("SuwaDiscardInfo", .success(DiscardFixture.infoAnswer(title: "Manga \(id)", source: RecsFixture.olympus)))
        server.respond("SuwaDiscardSet", .success(DiscardFixture.setAnswer(key: SuwayomiDiscardCodec.key(id))))
        await store.discard(mangaId: id, title: "Manga \(id)", serverSourceId: RecsFixture.olympus)
    }

    private func shownIds(_ viewModel: ForYouViewModel) -> [Int] {
        if case let .loaded(_, entries) = viewModel.state { return entries.map(\.mangaId) }
        return []
    }

    @Test func theListIsReadAgainOnlyAfterSixtySeconds() async {
        defer { RecsFixture.clearServer(key) }
        respond()
        let clock = TestClock()
        let viewModel = model(clock: clock)
        await viewModel.refreshIfNeeded()
        #expect(shownIds(viewModel) == [1645, 291, 500, 501])
        clock.now += 59
        await viewModel.refreshIfNeeded()
        #expect(server.count("SuwaRecsForYou") == 1)
        // the service computed another night while the app stayed open
        respond(list: [700, 701], reserve: [702])
        clock.now += 2
        await viewModel.refreshIfNeeded()
        #expect(server.count("SuwaRecsForYou") == 2)
        #expect(shownIds(viewModel) == [700, 701, 702])
    }

    @Test func aFailedReadAfterSixtySecondsKeepsWhatIsShown() async {
        defer { RecsFixture.clearServer(key) }
        respond()
        let clock = TestClock()
        let viewModel = model(clock: clock)
        await viewModel.refreshIfNeeded()
        server.respond("SuwaRecsForYou", .failure(URLError(.timedOut)))
        clock.now += 120
        await viewModel.refreshIfNeeded()
        #expect(server.count("SuwaRecsForYou") == 2)
        #expect(shownIds(viewModel) == [1645, 291, 500, 501])
    }

    @Test func theDiscardsOfTheServerHideTheCardsAndTheReserveFillsIn() async {
        defer { RecsFixture.clearServer(key) }
        respond(list: [1645, 291], reserve: [500, 501], discards: [("suwa.recs.no.v1.291", DiscardFixture.value(id: 291, title: "Manga 291", source: RecsFixture.olympus))])
        server.respond("SuwaDiscardLibrary", .success(DiscardFixture.libraryAnswer([])))
        let viewModel = model()
        await viewModel.refreshIfNeeded()
        #expect(shownIds(viewModel) == [1645, 500, 501])
    }

    @Test func discardsThatCouldNotBeReadKeepTheLastKnownOnes() async {
        defer { RecsFixture.clearServer(key) }
        respond(discards: [("suwa.recs.no.v1.291", DiscardFixture.value(id: 291, title: "Manga 291", source: RecsFixture.olympus))])
        server.respond("SuwaDiscardLibrary", .success(DiscardFixture.libraryAnswer([])))
        let clock = TestClock()
        let viewModel = model(clock: clock)
        await viewModel.refreshIfNeeded()
        #expect(shownIds(viewModel) == [1645, 500, 501])
        respond(discards: nil)
        clock.now += 61
        await viewModel.refreshIfNeeded()
        #expect(server.count("SuwaRecsForYou") == 2)
        #expect(shownIds(viewModel) == [1645, 500, 501])
        // and a read that does answer «none» does bring the card back
        respond(discards: [])
        clock.now += 61
        await viewModel.refreshIfNeeded()
        #expect(shownIds(viewModel) == [1645, 291, 500, 501])
    }

    @Test func aCardDiscardedRightNowIsHiddenAtPaintTimeAndTheCopyKeepsTheWholeList() async throws {
        defer { RecsFixture.clearServer(key) }
        respond()
        let cache = SuwayomiRecsCache(directory: nil)
        let store = SuwayomiDiscardStore(parentKey: key, transport: server.transport)
        let viewModel = model(store: store, cache: cache)
        await viewModel.refreshIfNeeded()
        await discard(291, in: store)
        #expect(shownIds(viewModel) == [1645, 500, 501])
        // R11: what is stored is the list as the service wrote it, not the filtered one
        let stored: SuwayomiRecs.ForYouResult? = await cache.memory("\(key)|for-you")
        #expect(stored?.entries.map(\.mangaId) == [1645, 291])
        #expect(stored?.reserve.map(\.mangaId) == [500, 501])
    }

    // MARK: States (D22, R16)

    @Test func searchingMoreShowsOnlyWithAPublishedReserveThatRanOut() async {
        defer { RecsFixture.clearServer(key) }
        // a short list from the start, nothing discarded: nothing ran out
        respond()
        let viewModel = model()
        await viewModel.refreshIfNeeded()
        #expect(viewModel.searchingMore == false)
    }

    @Test func withTwentyAfterTheReserveRanOutItSaysItIsLookingForMore() async {
        defer { RecsFixture.clearServer(key) }
        let list = Array(1...20)
        respond(list: list, reserve: [21], discards: [])
        let store = SuwayomiDiscardStore(parentKey: key, transport: server.transport)
        let viewModel = model(store: store)
        await viewModel.refreshIfNeeded()
        #expect(shownIds(viewModel).count == 20)
        #expect(viewModel.searchingMore == false)
        await discard(3, in: store)
        #expect(shownIds(viewModel).count == 20) // the reserve came in
        #expect(viewModel.searchingMore == false)
        await discard(4, in: store)
        #expect(shownIds(viewModel).count == 19)
        #expect(viewModel.searchingMore)
    }

    /// Characterization: an old service (no reserve) never says «Buscando más».
    @Test func withoutAReserveItNeverSaysItIsLookingForMore() async {
        defer { RecsFixture.clearServer(key) }
        respond(list: [1, 2, 3], reserve: nil, discards: nil)
        let store = SuwayomiDiscardStore(parentKey: key, transport: server.transport)
        let viewModel = model(store: store)
        await viewModel.refreshIfNeeded()
        await discard(1, in: store)
        #expect(shownIds(viewModel) == [2, 3])
        #expect(viewModel.searchingMore == false)
    }

    @Test func everythingDiscardedIsItsOwnStateNotNoRecommendations() async {
        defer { RecsFixture.clearServer(key) }
        respond(list: [1], reserve: [], discards: [])
        let store = SuwayomiDiscardStore(parentKey: key, transport: server.transport)
        let viewModel = model(store: store)
        await viewModel.refreshIfNeeded()
        await discard(1, in: store)
        #expect(viewModel.state == .allDiscarded)
        #expect(viewModel.state.messageKey.flatMap { spanishText($0) } == "Has descartado todas las recomendaciones de ahora")
    }

    @Test func aServiceWithNothingPublishedIsStillNoRecommendations() async {
        defer { RecsFixture.clearServer(key) }
        server.respond("SuwaRecsForYou", .success(RecsFixture.forYouAnswer(recs: nil, reserva: nil, estado: nil, discards: [])))
        let viewModel = model()
        await viewModel.refreshIfNeeded()
        #expect(viewModel.state == .empty)
    }
}

/// A text of the app in Spanish.
func spanishText(_ key: String) -> String? {
    guard let path = Bundle.main.path(forResource: "es", ofType: "lproj"), let bundle = Bundle(path: path) else { return nil }
    let text = bundle.localizedString(forKey: key, value: "·sin traducir·", table: nil)
    return text == "·sin traducir·" ? nil : text
}
