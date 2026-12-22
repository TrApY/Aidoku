//
//  NewChaptersRule.swift
//  Aidoku
//
//  SUWA-50 D11-D13, D17, D21: what the check of new chapters remembers of each connection, and what it decides with an
//  answer of the server. Pure: no request, no database, no clock.
//

import Foundation

/// Whether the series with new chapters are read again over cellular data when «only on Wi-Fi» is on.
/// PROVISIONAL (D21): this constant is the only switch.
enum RereadOnCellular: Sendable, CaseIterable {
    /// When the app comes back or the library appears, only the ones with new chapters.
    case whenOpeningApp
    /// Never: they wait for Wi-Fi.
    case never

    static let current: Self = .whenOpeningApp
}

/// What a check was started by.
enum NewChaptersTrigger: Sendable {
    /// Its own background task: it notifies.
    case background
    /// The app comes back, or the library appears: the user is looking, it doesn't notify.
    case opening
    /// The daily refresh in the background, before reading the series: it notifies, and the refresh reads them.
    case daily
}

/// What is remembered of a connection, on this device only.
struct NewChaptersState: Codable, Equatable, Sendable {
    /// Why a series waits to be read again.
    enum Reason: String, Codable, Sendable {
        case news
        case seeded
    }

    struct Pending: Codable, Equatable, Sendable {
        var reason: Reason
        /// The mark when it was put here: if it is another one after reading the series, there was something newer.
        var stamp: Int
        var failures = 0
    }

    /// Chapters are asked for from this long before the mark: the server writes the time before it saves them.
    static let margin = 600
    static let maxFailures = 5

    /// The server's address: another one is another server.
    var address: String
    /// The highest `fetchedAt` seen (the server's clock, in seconds).
    var mark: Int
    /// The chapters already looked at inside the margin, with their `fetchedAt`.
    var seen: [Int: Int] = [:]
    /// The series that were in the library of the app and of the server.
    var known: Set<Int> = []
    /// The series whose chapters have to be read again.
    var pending: [Int: Pending] = [:]
    /// The series whose new chapters were written in the background: their download ahead is asked for when the app
    /// comes back or in the daily refresh (D14).
    var ahead: Set<Int> = []

    /// The new chapters win over the seeding, and are never downgraded.
    mutating func putOff(_ series: Int, _ reason: Reason) {
        if reason == .seeded, pending[series] != nil { return }
        pending[series] = .init(reason: reason, stamp: mark)
    }
}

extension NewChaptersState {
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        address = try values.decode(String.self, forKey: .address)
        mark = try values.decode(Int.self, forKey: .mark)
        seen = try values.decode([Int: Int].self, forKey: .seen)
        known = try values.decode(Set<Int>.self, forKey: .known)
        pending = try values.decode([Int: Pending].self, forKey: .pending)
        ahead = try values.decodeIfPresent(Set<Int>.self, forKey: .ahead) ?? [] // saved before it existed
    }
}

enum NewChaptersRule {
    /// A series of the app's library, as the rule needs it.
    struct Series: Sendable {
        /// One of the settings that skip titles when the library updates leaves it out.
        var skipped = false
        /// The scanlators its page shows ([]: all of them).
        var scanlators: [String] = []
        /// Chapters read in the app.
        var readChapters: Set<Int> = []
        /// Numbers of the chapters read in the app.
        var readNumbers: Set<Float> = []
    }

    struct Outcome: Sendable {
        var state: NewChaptersState
        /// The chapters to tell about, by series.
        var alerts: [Int: [SuwayomiNewChapters.Chapter]] = [:]
        /// The series this check answers for: the daily refresh says nothing of them.
        var covered: Set<Int> = []
    }

    /// The first time, another server, or an older one (a restored backup): what there is now is not news.
    static func seed(
        _ answer: SuwayomiNewChapters, address: String, previous: NewChaptersState?, series: [Int: Series]
    ) -> Outcome {
        var state = NewChaptersState(address: address, mark: answer.newest)
        state.seen = seen(answer.chapters, mark: state.mark)
        state.known = answer.library.intersection(series.keys)
        if let previous, previous.address == address {
            state.pending = previous.pending
            state.ahead = previous.ahead
        }
        for id in state.known where series[id]?.skipped == false {
            state.putOff(id, .seeded)
        }
        return .init(state: state)
    }

    /// `state`: the one of the same server the chapters were asked for with, or a newer one.
    static func apply(_ answer: SuwayomiNewChapters, to state: NewChaptersState, series: [Int: Series]) -> Outcome {
        var outcome = Outcome(state: state)
        let new = answer.chapters.filter { state.seen[$0.id] == nil && $0.fetchedAt > state.mark - NewChaptersState.margin }
        outcome.state.mark = max(state.mark, answer.newest, new.map(\.fetchedAt).max() ?? 0)
        outcome.state.seen = state.seen
            .merging(new.map { ($0.id, $0.fetchedAt) }) { _, new in new }
            .filter { $0.value > outcome.state.mark - NewChaptersState.margin }
        outcome.covered = state.known.intersection(answer.library).intersection(series.keys)

        for (id, chapters) in Dictionary(grouping: new, by: \.mangaId) {
            guard let entry = series[id], !entry.skipped else { continue }
            guard state.known.contains(id) else {
                // just added (or migrated to): its chapters are not news
                outcome.state.putOff(id, .seeded)
                continue
            }
            outcome.state.putOff(id, .news)
            let read = entry.readNumbers.union(answer.chapters.filter { $0.mangaId == id && $0.isRead }.compactMap(\.chapterNumber))
            let alerts = chapters.filter { chapter in
                if chapter.isRead || entry.readChapters.contains(chapter.id) { return false }
                // -1 is «no number»: those are not the same chapter
                if let number = chapter.chapterNumber, number >= 0, read.contains(number) { return false }
                return entry.scanlators.isEmpty || entry.scanlators.contains(chapter.scanlator ?? "")
            }
            if !alerts.isEmpty {
                outcome.alerts[id] = alerts
            }
        }

        // a series taken out of the server library for a while is still known; one out of the app's is not
        outcome.state.known = state.known.union(answer.library).intersection(series.keys)
        outcome.state.pending = outcome.state.pending.filter { series[$0.key] != nil }
        return outcome
    }

    private static func seen(_ chapters: [SuwayomiNewChapters.Chapter], mark: Int) -> [Int: Int] {
        Dictionary(chapters.map { ($0.id, $0.fetchedAt) }) { first, _ in first }
            .filter { $0.value > mark - NewChaptersState.margin }
    }

    /// Whether a series can be read again now (D21).
    static func mayReread(
        _ reason: NewChaptersState.Reason,
        trigger: NewChaptersTrigger,
        network: NetworkDataType,
        onlyOnWifi: Bool,
        cellular: RereadOnCellular = .current
    ) -> Bool {
        if !onlyOnWifi || network == .wifi { return true }
        return cellular == .whenOpeningApp && trigger == .opening && reason == .news
    }
}
