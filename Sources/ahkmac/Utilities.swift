import Foundation

/// The clock of every timing in the glue: seconds of system uptime (monotonic). Core takes it
/// as an injected `now`.
enum Clock {
    static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Whole milliseconds since `start`, a `now()` value; for logs.
    static func elapsedMs(since start: TimeInterval) -> Int { Int((now() - start) * 1000) }
}

/// One value behind an `NSLock`, for any thread. (`NSLock.withLock` needs macOS 14.)
final class Locked<Value> {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Value) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    /// Sets `newValue` and returns the value it replaced, in one step.
    func exchange(_ newValue: Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        let previous = value
        value = newValue
        return previous
    }
}
