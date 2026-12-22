//
//  RegisteredSetting.swift
//  AidokuTests
//
//  The registration domain of `UserDefaults` is of the whole process, not of the store a test registers on: what a test
//  registers is seen by the rest of them, and by the app.
//

import Foundation

enum RegisteredSetting {
    static var domain: [String: Any] {
        UserDefaults.standard.volatileDomain(forName: UserDefaults.registrationDomain)
    }

    /// Runs `body` with `values` registered.
    static func with<T>(_ values: [String: Any], _ body: () throws -> T) rethrows -> T {
        UserDefaults.standard.register(defaults: values)
        return try body()
    }
}
