//
//  MigrationShortfall.swift
//  Aidoku
//
//  Whether the destination of a migration falls short of where the user is (SUWA-53 M9): replacing the original with
//  it would lose the place in the series, and what is downloaded and is not there.
//

import AidokuRunner
import Foundation

struct MigrationShortfall: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// Its last chapter is before the one the user is at.
        case endsBefore
        /// It goes further, but without the unfinished chapter.
        case missingChapter
        /// Nothing that was read can be found in its chapters.
        case noMatch
    }

    var kind: Kind
    /// The highest number of the destination.
    var reaches: Float?
    /// Where the user is: the highest number completed, or the unfinished one if it is further on.
    var current: Float?
    /// The numbers are volumes (what was read has no chapter numbers).
    var byVolume = false

    /// nil if the destination is good enough. A gap below what was read does not count.
    static func check(old: [MigrationHistory.Entry], newChapters: [AidokuRunner.Chapter]) -> MigrationShortfall? {
        let read = old.filter { $0.completed || $0.progress > 0 }
        guard !read.isEmpty else { return nil }

        // chapter numbers, or volumes if what was read has none (a negative number is «no number»)
        func valid(_ number: Float?) -> Float? { number.flatMap { $0 >= 0 ? $0 : nil } }
        let completed = read.filter(\.completed)
        let byVolume = !(completed.isEmpty ? read : completed).contains { valid($0.chapter) != nil }
        func number(_ entry: MigrationHistory.Entry) -> Float? { valid(byVolume ? entry.volume : entry.chapter) }

        let there = newChapters.compactMap { valid(byVolume ? $0.volumeNumber : $0.chapterNumber) }
        let highestRead = completed.compactMap(number).max()
        // an unfinished chapter up to the highest completed one is taken as read
        let unfinished = read.filter { entry in !entry.completed && number(entry).map { $0 > highestRead ?? -1 } == true }
        let current = (unfinished.compactMap(number) + [highestRead].compactMap { $0 }).max()

        guard let reaches = there.max(), let current else {
            return .init(kind: .noMatch, reaches: there.max(), current: current, byVolume: byVolume)
        }
        if floor(reaches) < floor(current) {
            return .init(kind: .endsBefore, reaches: reaches, current: current, byVolume: byVolume)
        }
        // as the migration pairs it: the same number in another volume is another chapter
        let unpaired = unfinished.filter { MigrationHistory.plan(old: completed + [$0], newChapters: newChapters).inProgress.isEmpty }
        if let missing = unpaired.compactMap(number).max() {
            return .init(kind: .missingChapter, reaches: reaches, current: missing, byVolume: byVolume)
        }
        let plan = MigrationHistory.plan(old: old, newChapters: newChapters)
        if plan.completed.isEmpty && plan.inProgress.isEmpty {
            return .init(kind: .noMatch, reaches: reaches, current: current, byVolume: byVolume)
        }
        return nil
    }
}
