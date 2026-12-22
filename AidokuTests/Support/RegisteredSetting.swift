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

    /// Runs `body` with `values` registered, and then puts back what was there, also if it fails.
    static func with<T>(_ values: [String: Any], _ body: () throws -> T) rethrows -> T {
        let before = domain
        defer { for key in values.keys { put(before[key], for: key) } }
        UserDefaults.standard.register(defaults: values)
        return try body()
    }

    /// Only that key, on what there is now: putting the whole domain back would take out what another test has
    /// registered in the meantime.
    static func put(_ value: Any?, for key: String) {
        if let value {
            UserDefaults.standard.register(defaults: [key: value])
        } else {
            var now = domain
            now[key] = nil
            UserDefaults.standard.setVolatileDomain(now, forName: UserDefaults.registrationDomain)
        }
    }
}
