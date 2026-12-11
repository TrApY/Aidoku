//
//  EventuallyTests.swift
//  AidokuTests
//
//  SUWA-42 D1: the polling helper `eventually` returns true as soon as the condition holds, false when the time
//  runs out, and does not hang when the condition throws.
//

import Foundation
import Testing

@testable import Aidoku

@MainActor
@Suite struct EventuallyTests {
    private struct Boom: Error {}

    /// Counts the calls of a condition (the tests run on the main actor).
    private final class Calls {
        var count = 0
    }

    @Test func itReturnsTrueAsSoonAsTheConditionHolds() async throws {
        let calls = Calls()
        let result = try await eventually(timeout: .seconds(3600), every: .milliseconds(10)) {
            calls.count += 1
            return calls.count == 3
        }
        #expect(result)
        #expect(calls.count == 3, "the condition was asked \(calls.count) times, not 3")
    }

    @Test func itReturnsFalseWhenTheTimeRunsOut() async throws {
        let calls = Calls()
        let start = ContinuousClock.now
        let result = try await eventually(timeout: .seconds(1), every: .milliseconds(20)) {
            calls.count += 1
            return false
        }
        let waited = ContinuousClock.now - start
        #expect(result == false)
        #expect(waited >= .seconds(1), "it gave up after \(waited), before the 1 s deadline")
        #expect(calls.count >= 2, "it asked only \(calls.count) times: it did not ask again after waiting")
    }

    @Test func aConditionThatThrowsEndsTheWaitWithThatError() async throws {
        let calls = Calls()
        await #expect(throws: Boom.self) {
            try await eventually(timeout: .seconds(3600), every: .milliseconds(10)) {
                calls.count += 1
                throw Boom()
            }
        }
        #expect(calls.count == 1, "the condition was asked \(calls.count) times after throwing")
    }
}
