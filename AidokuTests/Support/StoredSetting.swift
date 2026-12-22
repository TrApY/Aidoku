//
//  StoredSetting.swift
//  AidokuTests
//
//  What is stored in `UserDefaults.standard`, without what is only registered: a test that changes a setting leaves it as
//  it was, stored or not, also if it fails.
//

import Foundation
import Testing

@testable import Aidoku

enum StoredSetting {
    static func value(_ key: String) -> Any? {
        Bundle.main.bundleIdentifier.flatMap { UserDefaults.standard.persistentDomain(forName: $0) }?[key]
    }

    /// nil: nothing was stored.
    static func putBack(_ value: Any?, for key: String) {
        UserDefaults.standard.set(value, forKey: key)
    }
}

/// Each test runs with a setting stored, which wins over what another test may have registered.
struct StoredSettingTrait: TestTrait, SuiteTrait, TestScoping {
    let key: String
    let store: @Sendable () -> Void

    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @concurrent @Sendable () async throws -> Void) async throws {
        guard testCase != nil else { return try await function() }
        let before = StoredSetting.value(key)
        defer { StoredSetting.putBack(before, for: key) }
        store()
        try await function()
    }
}

extension Trait where Self == StoredSettingTrait {
    static func stored<Value: Sendable>(_ setting: SettingsKey<Value>, _ value: Value) -> Self {
        .init(key: setting.key) { setting.set(value) }
    }
}
