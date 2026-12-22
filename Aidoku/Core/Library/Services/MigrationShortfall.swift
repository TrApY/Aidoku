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
        return nil // pendiente[M9#5]
    }
}
