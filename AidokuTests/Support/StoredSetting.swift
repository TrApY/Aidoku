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

/// Puts back what was stored under these keys when each test ends.
struct StoredSettingTrait: TestTrait, SuiteTrait, TestScoping {
    let keys: [String]
    var store: @Sendable () -> Void = {}

    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @concurrent @Sendable () async throws -> Void) async throws {
        guard testCase != nil else { return try await function() }
        let before = keys.map(StoredSetting.value)
        defer { for (key, value) in zip(keys, before) { StoredSetting.putBack(value, for: key) } }
        store()
        try await function()
    }
}

extension Trait where Self == StoredSettingTrait {
    /// Each test runs with this value stored, which wins over what another test may have registered.
    static func stored<Value: Sendable>(_ setting: SettingsKey<Value>, _ value: Value) -> Self {
        .init(keys: [setting.key]) { setting.set(value) }
    }

    static func puttingBack(_ keys: String...) -> Self { .init(keys: keys) }
}
