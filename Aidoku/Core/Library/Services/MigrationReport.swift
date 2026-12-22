//
//  MigrationReport.swift
//  Aidoku
//
//  What a migration did (SUWA-53): the entries that went well and the ones left exactly as they were, with why.
//

import AidokuRunner
import Foundation

struct MigrationFailure: Sendable {
    enum Reason: Equatable, Sendable {
        /// The destination's details and chapters could not be read (or the request was cancelled).
        case noResponse
        /// The destination answered without a single chapter.
        case noChapters
        /// The migration could not be saved.
        case notSaved
        /// The destination does not reach where the user is.
        case shortfall(MigrationShortfall)

        var isShortfall: Bool {
            if case .shortfall = self { true } else { false }
        }
    }

    var series: AidokuRunner.Manga
    var destination: AidokuRunner.Manga
    /// The name of the destination's source (its key if it is not installed).
    var sourceName: String
    var reason: Reason
}

struct MigrationReport: Sendable {
    struct Migrated: Sendable {
        var from: AidokuRunner.Manga
        var to: AidokuRunner.Manga
    }

    var migrated: [Migrated] = []
    /// The entries that had a destination and were not touched.
    var failures: [MigrationFailure] = []

    var shortfalls: [MigrationFailure] { failures.filter(\.reason.isShortfall) }

    mutating func add(_ other: MigrationReport) {
        migrated += other.migrated
        failures += other.failures
    }

    /// This report after migrating again some of its failures: `round` says what became of them.
    func merging(_ round: MigrationReport, of ids: Set<MangaIdentifier>) -> MigrationReport {
        var report = self
        report.failures.removeAll { ids.contains($0.series.identifier) }
        report.add(round)
        return report
    }

    /// The failures in the order the entries were given.
    mutating func sortFailures(by series: [AidokuRunner.Manga]) {
        let order = Dictionary(series.enumerated().map { ($1.identifier, $0) }) { first, _ in first }
        failures.sort { order[$0.series.identifier] ?? .max < order[$1.series.identifier] ?? .max }
    }
}
