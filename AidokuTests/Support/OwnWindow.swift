//
//  OwnWindow.swift
//  AidokuTests
//
//  One at a time, the tests that put a screen of their own in front: the app presents its loading indicator and its
//  alerts over whatever window is in front, which could be the one of another test.
//

import Testing

@testable import Aidoku

struct OwnWindowTrait: TestTrait, SuiteTrait, TestScoping {
    private static let turn = SuwayomiSearchLimiter(limit: 1)

    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @concurrent @Sendable () async throws -> Void) async throws {
        guard testCase != nil else { return try await function() }
        try await Self.turn.run { try await function() }
    }
}

extension Trait where Self == OwnWindowTrait {
    static var ownWindow: Self { .init() }
}
