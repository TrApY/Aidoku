//
//  BackupSaveTests.swift
//  AidokuTests
//
//  SUWA-49 A3: a backup that can't be saved says so, and an automatic one that can't is not counted as made.
//  `saveAndRename` and `writeToMissingDirectoryFails` are from Aidoku/Aidoku (6e13b9c6).
//

import Foundation
import Testing

@testable import Aidoku

@Suite(.serialized) struct BackupSaveTests {
    private struct DiskFull: Error {}

    private let failing = BackupManager(write: { _, _ in throw DiskFull() })

    @Test func saveAndRename() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let backup = Backup(date: .now, name: "original")
        try await BackupManager.shared.save(backup: backup, url: url)
        #expect(Backup.load(from: url)?.name == "original")
        let renamed = try await BackupManager.shared.renameBackup(url: url, name: "renamed")
        #expect(renamed)
        #expect(Backup.load(from: url)?.name == "renamed")
    }

    @Test func writeToMissingDirectoryFails() async {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("backup.aib")
        await #expect(throws: (any Error).self) {
            try await BackupManager.shared.save(backup: Backup(date: .now), url: url)
        }
    }

    @Test func aRenameThatIsNotWrittenFailsAndKeepsTheBackup() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try await BackupManager.shared.save(backup: Backup(date: .now, name: "original"), url: url)
        await #expect(throws: DiskFull.self) {
            _ = try await failing.renameBackup(url: url, name: "renamed")
        }
        #expect(Backup.load(from: url)?.name == "original")
    }

    @Test func aNewBackupThatIsNotWrittenFails() async {
        await #expect(throws: DiskFull.self) {
            try await failing.saveNewBackup(options: .init(
                libraryEntries: false, history: false, chapters: false, tracking: false, readingSessions: false, vocabulary: false,
                updates: false, categories: false, settings: false, sourceLists: false, sensitiveSettings: false
            ))
        }
    }

    @Test func anAutomaticBackupThatIsNotWrittenIsNotCounted() async throws {
        let auto = AppSettings.backups.autoBackups
        let keys = [auto.enabled.key, auto.lastBackup.key]
        let stored = keys.map { UserDefaults.standard.object(forKey: $0) }
        let before = Set(BackupManager.backupUrls)
        try FileManager.default.createDirectory(at: BackupManager.directory, withIntermediateDirectories: true)
        // one more than the ones kept: a backup that counts takes the oldest out
        let old = (0..<5).map { BackupManager.directory.appendingPathComponent("s49-\(UUID().uuidString)-\($0).aib") }
        for (index, url) in old.enumerated() {
            try await BackupManager.shared.save(backup: Backup(date: Date(timeIntervalSince1970: Double(index)), automatic: true), url: url)
        }
        defer {
            for (key, value) in zip(keys, stored) { UserDefaults.standard.set(value, forKey: key) }
            for url in Set(BackupManager.backupUrls).subtracting(before) { try? FileManager.default.removeItem(at: url) }
        }
        let last = Date(timeIntervalSince1970: 1_750_000_000)
        auto.enabled.set(true)
        auto.lastBackup.set(last)

        #expect(await !failing.createAutoBackup())
        #expect(auto.lastBackup.get() == last)
        #expect(old.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })

        #expect(await BackupManager.shared.createAutoBackup())
        #expect(auto.lastBackup.get() > last)
        #expect(!old.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }
}
