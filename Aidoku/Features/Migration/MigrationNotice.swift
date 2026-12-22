//
//  MigrationNotice.swift
//  Aidoku
//
//  What the migration screens do once a migration ends (SUWA-53 M3, M9): close, stay, or say what was not migrated.
//  Pure: the report and the kind of screen go in, the next step comes out.
//

import Foundation

/// The screen a migration was started from.
enum MigrationMode: Sendable, Equatable {
    /// One entry: the search of its destination.
    case single
    /// Several entries at once.
    case several
    /// The one the app opens itself when a source changed its ids: it has no close button.
    case forced
}

struct MigrationNotice: Equatable, Sendable {
    enum Action: Equatable, Sendable {
        case migrateAnyway
        case cancel
        case retry
        case exit
        case accept

        var title: String {
            switch self {
                case .migrateAnyway: NSLocalizedString("MIGRATION_ANYWAY")
                case .cancel: NSLocalizedString("CANCEL")
                case .retry: NSLocalizedString("RETRY")
                case .exit: NSLocalizedString("MIGRATION_EXIT")
                case .accept: NSLocalizedString("OK")
            }
        }
    }

    var title: String
    var message: String
    var actions: [Action]
}

enum MigrationStep: Equatable, Sendable {
    case close
    case stay
    case notice(MigrationNotice)
    /// Migrate again only these entries.
    case run(Set<MangaIdentifier>, allowShortfall: Bool)
}

enum MigrationFlow {
    /// The step after a round. `asked`: «migrate anyway?» was already answered.
    static func next(report: MigrationReport, mode: MigrationMode, policy: MigrationShortfallPolicy, asked: Bool) -> MigrationStep {
        guard !report.failures.isEmpty else { return .close }
        if policy == .ask, !asked, !report.shortfalls.isEmpty {
            return .notice(question(report.shortfalls, mode: mode))
        }
        return .notice(notMigrated(report.failures, mode: mode))
    }

    /// The step after a button of the notice.
    static func next(after action: MigrationNotice.Action, report: MigrationReport, mode: MigrationMode) -> MigrationStep {
        switch action {
            case .exit:
                return .close
            case .retry:
                return .run(Set(report.failures.map(\.series.identifier)), allowShortfall: false)
            case .migrateAnyway:
                return .run(Set(report.shortfalls.map(\.series.identifier)), allowShortfall: true)
            case .accept:
                return mode == .several ? .close : .stay
            case .cancel:
                switch mode {
                    case .single:
                        return .stay
                    case .several:
                        return .notice(notMigrated(report.failures, mode: mode))
                    case .forced:
                        // what is left can get another destination, or be migrated again
                        let others = report.failures.count > report.shortfalls.count
                        return others ? .notice(notMigrated(report.failures, mode: mode)) : .stay
                }
        }
    }

    /// The forced screen has no close button: it gets a way out if there is nothing to migrate, or after a failure.
    static func showsExit(mode: MigrationMode, isLoading: Bool, matchedCount: Int, hasFailed: Bool) -> Bool {
        mode == .forced && !isLoading && (matchedCount < 1 || hasFailed)
    }
}

// MARK: Texts

extension MigrationFlow {
    /// Lines of a list of entries; the rest is only counted.
    static let maxLines = 8

    private static func question(_ failures: [MigrationFailure], mode: MigrationMode) -> MigrationNotice {
        .init(
            title: NSLocalizedString("MIGRATION_ANYWAY_QUESTION"),
            message: mode == .single ? failures.first.map { text(for: $0) } ?? "" : lines(failures),
            actions: mode == .forced ? [.migrateAnyway, .cancel, .exit] : [.migrateAnyway, .cancel]
        )
    }

    private static func notMigrated(_ failures: [MigrationFailure], mode: MigrationMode) -> MigrationNotice {
        if mode == .single, let failure = failures.first {
            return .init(title: NSLocalizedString("MIGRATION_NOT_DONE"), message: text(for: failure), actions: [.accept])
        }
        let title = failures.count == 1
            ? NSLocalizedString("MIGRATION_NOT_DONE_ONE")
            : String(format: NSLocalizedString("MIGRATION_NOT_DONE_%i"), failures.count)
        let untouched = NSLocalizedString(failures.count == 1 ? "MIGRATION_UNTOUCHED_ONE" : "MIGRATION_UNTOUCHED_MANY")
        let actions: [MigrationNotice.Action] = if mode == .several {
            [.accept]
        } else {
            // trying again changes nothing for a destination that falls short
            failures.allSatisfy(\.reason.isShortfall) ? [.accept, .exit] : [.retry, .exit]
        }
        return .init(title: title, message: lines(failures) + "\n" + untouched, actions: actions)
    }

    /// The notice of one entry.
    static func text(for failure: MigrationFailure) -> String {
        switch failure.reason {
            case .noResponse, .noChapters:
                String(format: NSLocalizedString("MIGRATION_NO_CHAPTERS_%@_%@"), failure.destination.title, failure.sourceName)
            case .notSaved:
                NSLocalizedString("MIGRATION_NOT_SAVED")
            case let .shortfall(shortfall):
                text(for: shortfall)
        }
    }

    static func text(for shortfall: MigrationShortfall) -> String {
        switch shortfall.kind {
            case .endsBefore:
                String(format: NSLocalizedString("MIGRATION_ENDS_BEFORE_%@_%@"), number(shortfall.reaches), number(shortfall.current))
            case .missingChapter:
                String(
                    format: NSLocalizedString(shortfall.byVolume ? "MIGRATION_MISSING_VOLUME_%@" : "MIGRATION_MISSING_CHAPTER_%@"),
                    number(shortfall.current)
                )
            case .noMatch:
                NSLocalizedString("MIGRATION_NO_MATCH")
        }
    }

    private static func lines(_ failures: [MigrationFailure]) -> String {
        var lines = failures.prefix(maxLines).map { failure in
            let reason = switch failure.reason {
                case .noResponse: String(format: NSLocalizedString("MIGRATION_LINE_NO_RESPONSE_%@"), failure.sourceName)
                case .noChapters: String(format: NSLocalizedString("MIGRATION_LINE_NO_CHAPTERS_%@"), failure.sourceName)
                case .notSaved: NSLocalizedString("MIGRATION_LINE_NOT_SAVED")
                case let .shortfall(shortfall): text(for: shortfall)
            }
            return "«\(failure.series.title)»: \(reason)"
        }
        let rest = failures.count - lines.count
        if rest > 0 {
            lines.append(rest == 1 ? NSLocalizedString("MIGRATION_AND_ONE_MORE") : String(format: NSLocalizedString("MIGRATION_AND_%i_MORE"), rest))
        }
        return lines.joined(separator: "\n")
    }

    /// 300 → «300», 300.5 → «300.5»
    private static func number(_ value: Float?) -> String {
        guard let value else { return "?" }
        return value == floor(value) ? String(Int(value)) : String(value)
    }
}
