import Foundation

/// The clock of every timing in the glue: seconds of system uptime (monotonic). Core takes it
/// as an injected `now`.
enum Clock {
    static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Whole milliseconds since `start`, a `now()` value; for logs.
    static func elapsedMs(since start: TimeInterval) -> Int { Int((now() - start) * 1000) }
}
