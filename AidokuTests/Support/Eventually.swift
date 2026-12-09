//
//  Eventually.swift
//  AidokuTests
//
//  SUWA-42 D1: wait for a condition by polling, with a deadline, instead of a fixed `Task.sleep` followed by an
//  assertion (a bet on how busy the simulator is). Negative assertions («not completed», «not written») go AFTER
//  the positive signal that proves the work already happened (SUWA-42 D2).
//

import Foundation
import Testing

/// Polls `condition` every `every` until it holds (returns `true` at once) or `timeout` runs out (returns `false`).
/// A condition that throws ends the wait with that error: it never hangs. If `expected` is given and the time runs
/// out, an issue saying what was expected is recorded too, so a failing wait explains itself.
///
/// It runs on the caller's actor (`isolation`), so the condition can read `@MainActor` state without hops.
@discardableResult
func eventually(
    _ expected: String? = nil,
    timeout: Duration = .seconds(20),
    every: Duration = .milliseconds(100),
    isolation: isolated (any Actor)? = #isolation,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: () async throws -> Bool
) async throws -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while true {
        if try await condition() { return true }
        if clock.now >= deadline { break }
        try await Task.sleep(for: min(every, clock.now.duration(to: deadline)))
    }
    if let expected {
        Issue.record("Se agotó el plazo de \(timeout) esperando: \(expected)", sourceLocation: sourceLocation)
    }
    return false
}
