//
//  ManualSleeper.swift
//  AidokuTests
//
//  SUWA-45 R2 A10: the time of a notice is whatever this says, not the wall clock. It records how long each
//  sleep was asked for and holds it until `release()`; a cancelled sleep ends at once, like the real one.
//

import Foundation

@testable import Aidoku

final class ManualSleeper: @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [TimeInterval] = []
    private var released = false

    var requested: [TimeInterval] { lock.withLock { asked } }

    var sleep: NoticeSleep {
        { [self] seconds in
            lock.withLock { asked.append(seconds) }
            while !Task.isCancelled, !lock.withLock({ released }) {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
        }
    }

    func release() {
        lock.withLock { released = true }
    }
}

/// Counts how many times something happened, from any thread.
final class EventCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func increment() { lock.withLock { value += 1 } }
}
