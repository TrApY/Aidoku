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
        let start = ContinuousClock.now
        let result = try await eventually(timeout: .seconds(30), every: .milliseconds(10)) {
            calls.count += 1
            return calls.count == 3
        }
        #expect(result)
        #expect(calls.count == 3, "the condition was asked \(calls.count) times, not 3")
        #expect(ContinuousClock.now - start < .seconds(10), "it did not return as soon as the condition held")
    }

    @Test func itReturnsFalseWhenTheTimeRunsOut() async throws {
        let calls = Calls()
        let start = ContinuousClock.now
        let result = try await eventually(timeout: .milliseconds(300), every: .milliseconds(20)) {
            calls.count += 1
            return false
        }
        let waited = ContinuousClock.now - start
        #expect(result == false)
        #expect(waited >= .milliseconds(300), "it gave up after \(waited), before the 300 ms deadline")
        #expect(calls.count > 2, "it asked only \(calls.count) times: it did not poll")
    }

    @Test func aConditionThatThrowsEndsTheWaitWithThatError() async throws {
        let calls = Calls()
        let start = ContinuousClock.now
        await #expect(throws: Boom.self) {
            try await eventually(timeout: .seconds(30), every: .milliseconds(10)) {
                calls.count += 1
                throw Boom()
            }
        }
        #expect(calls.count == 1, "the condition was asked \(calls.count) times after throwing")
        #expect(ContinuousClock.now - start < .seconds(10), "it kept waiting after the error")
    }
}
