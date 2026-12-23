//
//  ChangeBroadcaster.swift
//  WhispererIOS
//
//  Multicasts `LibraryChange` to every live `changes()` subscriber. Each
//  subscriber gets its own AsyncStream; terminated streams unregister themselves.
//

import Foundation

nonisolated final class ChangeBroadcaster: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<LibraryChange>.Continuation] = [:]

    func stream() -> AsyncStream<LibraryChange> {
        AsyncStream(bufferingPolicy: .bufferingNewest(128)) { continuation in
            let id = UUID()
            lock.lock(); continuations[id] = continuation; lock.unlock()
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.lock(); self.continuations[id] = nil; self.lock.unlock()
            }
        }
    }

    func send(_ change: LibraryChange) {
        lock.lock(); let targets = Array(continuations.values); lock.unlock()
        for c in targets { c.yield(change) }
    }

    var subscriberCount: Int {
        lock.lock(); defer { lock.unlock() }
        return continuations.count
    }

    deinit {
        for c in continuations.values { c.finish() }
    }
}
