//
//  BackupSaveTests.swift
//  AidokuTests
//
//  SUWA-49 A3: a backup that can't be saved says so, and an automatic one that can't is not counted as made.
//  `saveAndRename` and `writeToMissingDirectoryFails` are from Aidoku/Aidoku (6e13b9c6).
//

import Foundation
import SwiftUI
import Testing
import UIKit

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

    /// SUWA-49 R1, C9: the conversion of Suwayomi asks for this one before touching anything.
    @Test func theOneBeforeTheConversionSaysWhetherItWasWritten() async {
        let before = Set(BackupManager.backupUrls)
        #expect(await !SuwayomiStartup.saveBackupBeforeConversion(manager: failing))
        #expect(Set(BackupManager.backupUrls) == before)
        #expect(await SuwayomiStartup.saveBackupBeforeConversion())
        let new = Set(BackupManager.backupUrls).subtracting(before)
        #expect(new.count == 1)
        for url in new { try? FileManager.default.removeItem(at: url) }
    }

    /// The sheet closes only if it was saved; if not, it says why and stays.
    @MainActor @Test(.ownWindow, arguments: [true, false]) func theSheetStaysOpenWithAnAlertIfItIsNotWritten(fails: Bool) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        let tries = Box(0)
        let manager = BackupManager(write: { _, _ in
            tries.change { $0 += 1 }
            if fails { throw DiskFull() }
        })
        let sheet = UIHostingController(rootView: BackupCreateView(manager: manager))
        await withCheckedContinuation { done in root.present(sheet, animated: false) { done.resume() } }
        func bar(_ view: UIView) -> UINavigationBar? { (view as? UINavigationBar) ?? view.subviews.lazy.compactMap(bar).first }
        // pressed until it saves: a bar that has just come up can miss it
        let pressed = try await eventually(every: .milliseconds(500)) {
            if let button = bar(sheet.view)?.topItem?.trailingItemGroups.flatMap(\.barButtonItems).last, let action = button.action {
                UIApplication.shared.sendAction(action, to: button.target, from: button, for: nil)
            }
            return tries.value > 0
        }
        #expect(pressed)
        func alert(_ controller: UIViewController?) -> UIAlertController? {
            guard let controller else { return nil }
            return (controller as? UIAlertController) ?? alert(controller.presentedViewController) ?? controller.children.lazy.compactMap(alert).first
        }
        if fails {
            #expect(try await eventually { alert(sheet)?.title == NSLocalizedString("BACKUP_SAVE_ERROR") })
            #expect(root.presentedViewController === sheet && !sheet.isBeingDismissed)
        } else {
            #expect(try await eventually { root.presentedViewController == nil })
        }
        window.isHidden = true
        previous?.makeKeyAndVisible()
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
