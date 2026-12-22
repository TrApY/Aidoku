//
//  SuwayomiMigration.swift
//  Aidoku
//
//  Keeps the Suwayomi server in step when a manga is migrated to another source (JoTa's rule: only the
//  new one stays in the server library, with what was read).
//

import AidokuRunner
import Foundation

/// What to do on the server when migrating `old` → `new`.
struct SuwayomiMigrationPlan: Equatable, Sendable {
    /// The Suwayomi track id the new manga gets (nil: the new one is not a server manga).
    var newTrackId: String?
    /// Put the new manga in the server library with what was read.
    var registerNew = false
    /// Take the old manga out of the server library.
    var removeOld = false

    static let none = SuwayomiMigrationPlan()

    static func trackId(for manga: MangaIdentifier) -> String {
        "\(manga.sourceKey)|\(manga.mangaKey)"
    }

    /// The address of a server source's connection (its key if it has none).
    static func server(of manga: MangaIdentifier, defaults: UserDefaults = .standard) -> String {
        let connection = SuwayomiConnections.shared.connectionKey(for: manga.sourceKey)
        let address = SuwayomiConnectionSettings.load(key: connection, defaults: defaults).server
        return SuwayomiConnectionSettings.normalizedServer(address)?.lowercased() ?? connection
    }

    /// - oldIsServer / newIsServer: a manga of a Suwayomi source with tracking on (`canRegister`).
    /// - oldLeavesLibrary: migrate and «migrate and keep history» (the old one leaves the Aidoku library),
    ///   not copy.
    static func make(
        old: MangaIdentifier,
        new: MangaIdentifier,
        oldIsServer: Bool,
        newIsServer: Bool,
        oldLeavesLibrary: Bool
    ) -> SuwayomiMigrationPlan {
        guard old != new else { return .none }
        var plan = SuwayomiMigrationPlan()
        if newIsServer {
            plan.newTrackId = trackId(for: new)
            plan.registerNew = true
        }
        // only the new one stays on the server; copying keeps the old one in both libraries
        plan.removeOld = oldIsServer && oldLeavesLibrary
        return plan
    }
}

struct SuwayomiRemoveFromLibraryPayload: Encodable, Sendable {
    let variables: Variables
    let query = """
        mutation RemoveFromServerLibrary($id: Int!) {
          updateManga(input: {id: $id, patch: {inLibrary: false}}) {
            manga {
              id
              inLibrary
            }
          }
        }
        """

    struct Variables: Encodable, Sendable {
        let id: Int
    }
}

extension SuwayomiApi {
    /// Whether the manga is in the server library now.
    func isInLibrary(sourceKey: String, seriesId: String) async throws -> Bool {
        guard let mangaId = Int(seriesId) else { throw SuwayomiTrackerError.invalidId }
        let state: SuwayomiInLibraryResponse = try await helper(sourceKey: sourceKey).request(
            body: SuwayomiInLibraryPayload(variables: .init(id: mangaId))
        )
        return state.data.manga.inLibrary
    }

    /// Takes the manga out of the server library.
    func removeFromLibrary(sourceKey: String, seriesId: String) async throws {
        guard let mangaId = Int(seriesId) else { throw SuwayomiTrackerError.invalidId }
        let _: SuwayomiUpdateMangaResponse = try await helper(sourceKey: sourceKey).request(
            body: SuwayomiRemoveFromLibraryPayload(variables: .init(id: mangaId))
        )
    }
}

extension SuwayomiTracker {
    /// Max time of each server request of a migration (nobody waits for them).
    static let migrationRequestTimeout: TimeInterval = 10

    /// Applies the plan on the server. Best effort: a failure is logged and never undoes the migration
    /// on the device (the new manga is put in the server library again by the tracker's next update).
    func applyMigration(
        _ plan: SuwayomiMigrationPlan,
        old: MangaIdentifier,
        new: MangaIdentifier,
        highestChapterRead: Float?
    ) async {
        if plan.registerNew, let newTrackId = plan.newTrackId {
            // the session's mark is not enough: another device may have taken it out since (SUWA-53 M5)
            markedInLibrary.remove(newTrackId)
            do {
                // in the server library, with the chapters up to what was read marked
                _ = try await register(trackId: newTrackId, highestChapterRead: highestChapterRead, earliestReadDate: nil)
            } catch {
                LogManager.logger.error("Suwayomi migration: unable to register \(newTrackId) on the server: \(error)")
            }
        }
        let removesOld = plan.removeOld ? await canRemove(old, replacedBy: new) : false
        if removesOld {
            do {
                try await api.removeFromLibrary(sourceKey: old.sourceKey, seriesId: old.mangaKey)
                markedInLibrary.remove(SuwayomiMigrationPlan.trackId(for: old))
            } catch {
                LogManager.logger.error("Suwayomi migration: unable to remove \(old.mangaKey) from the server library: \(error)")
            }
        }
    }

    /// The old manga leaves the server library only once the server says that the new one is in it, or it would stop
    /// looking for chapters of both (SUWA-53 M5). A new one that is not from a server has nothing to confirm.
    private func canRemove(_ old: MangaIdentifier, replacedBy new: MangaIdentifier) async -> Bool {
        guard new.sourceKey.hasPrefix(SuwayomiSourceRunner.sourceKeyPrefix) else { return true }
        // two sources can show the same manga of the same server
        if old.mangaKey == new.mangaKey, SuwayomiMigrationPlan.server(of: old) == SuwayomiMigrationPlan.server(of: new) {
            LogManager.logger.info("Suwayomi migration: \(old) and \(new) are the same manga of the server, it stays in its library")
            return false
        }
        do {
            if try await api.isInLibrary(sourceKey: new.sourceKey, seriesId: new.mangaKey) { return true }
            LogManager.logger.error("Suwayomi migration: \(new) is not in the server library, \(old) stays in it")
        } catch {
            LogManager.logger.error("Suwayomi migration: unable to confirm \(new) in the server library, \(old) stays in it: \(error)")
        }
        return false
    }
}
