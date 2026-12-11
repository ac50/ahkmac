import AhkMacCore
import CoreServices
import Foundation

/// Spec 5.4-1: whether ahkmac may send Apple Events to Finder, asked without prompting.
enum FinderPermission: Equatable {
    case granted, finderNotRunning, denied, consentNeeded, timedOut, other(Int32)
}

/// Spec 5.4-2 and 5.8: one row per Finder window and tab, read through osascript.
enum FinderFetch {
    case rows([FinderRow]), denied, failed(status: Int32, stderr: String), timedOut
}

/// Spec 5.4 steps 1–2, 5.6 and 5.8. `permission()` and `fetchRows()` block the caller (up to
/// `permissionWait` / `osascriptTimeout`): call them from the action queue, never from
/// the main thread or the event-tap callback. Results go to `Debug.log` only; beeps
/// and notices are the caller's decision.
enum FinderQuery {
    /// Spec 5.8: one row per `Finder window` (every tab is one): index, id, bounds, name and
    /// POSIX path, separated by character 31 and each ended by character 30 (`FinderOrder`).
    /// Each field has its own `try`, so a row without a path is still there for matching.
    static let script = """
        set out to ""
        set fs to character id 31 -- field separator
        set rs to character id 30 -- row separator
        tell application "Finder"
        	-- count must stay outside try: without Automation permission, -1743 has to surface.
        	-- Never "repeat with w in Finder windows": that iterates the files shown, not the windows.
        	set n to count Finder windows
        	repeat with i from 1 to n
        		set wid to 0
        		set bx to ""
        		set nm to ""
        		set p to ""
        		try
        			set p to POSIX path of (target of Finder window i as alias)
        		end try
        		try
        			set wid to id of Finder window i
        		end try
        		try
        			set b to bounds of Finder window i
        			set bx to ((item 1 of b) as text) & "," & (item 2 of b) & "," & (item 3 of b) & "," & (item 4 of b)
        		end try
        		try
        			set nm to name of Finder window i
        		end try
        		set out to out & i & fs & wid & fs & bx & fs & nm & fs & p & rs
        	end repeat
        end tell
        return out
        """

    private static let finderBundleID = "com.apple.finder"
    private static let osascriptPath = "/usr/bin/osascript"

    private static let permissionQueue = DispatchQueue(label: "ahkmac.finder.permission")
    private static let consentQueue = DispatchQueue(label: "ahkmac.finder.consent")
    private static let consentLock = NSLock()
    private static var consentInFlight = false

    /// Waits at most `permissionWait`. A call still running after that (it has been
    /// reported to hang) keeps the permission queue busy; its late answer is dropped.
    static func permission() -> FinderPermission {
        let answer = Slot<OSStatus>()
        let done = DispatchSemaphore(value: 0)
        permissionQueue.async {
            answer.set(Self.determine(askUserIfNeeded: false))
            done.signal()
        }
        guard done.wait(timeout: .now() + FinderFolderTuning.permissionWait) == .success,
              let status = answer.get() else {
            Debug.log("finder permission: no answer within \(FinderFolderTuning.permissionWait) s")
            return .timedOut
        }
        let result = classify(status)
        Debug.log("finder permission: \(result) (status \(status))")
        return result
    }

    /// Spec 5.4-1, consent case: asks again with the prompt allowed, on its own queue
    /// (the call blocks there until the user answers). Returns at once; while one
    /// request is waiting for the user, further calls do nothing. `onAnswer` gets the
    /// answer on the consent queue.
    static func requestConsentIfIdle(onAnswer: @escaping (FinderPermission) -> Void) {
        consentLock.lock()
        let alreadyAsking = consentInFlight
        consentInFlight = true
        consentLock.unlock()
        guard !alreadyAsking else {
            Debug.log("finder consent: a prompt is already waiting for the user")
            return
        }
        consentQueue.async {
            let status = Self.determine(askUserIfNeeded: true)
            Self.consentLock.lock()
            Self.consentInFlight = false
            Self.consentLock.unlock()
            let answer = Self.classify(status)
            Debug.log("finder consent: \(answer) (status \(status))")
            onAnswer(answer)
        }
    }

    /// Runs `script` in an osascript child process (spec 5.6: a stuck child can be
    /// killed, an in-process Apple Event cannot). After `osascriptTimeout` the child
    /// gets SIGTERM, then SIGKILL if it is still there after `osascriptKillGrace`.
    static func fetchRows() -> FinderFetch {
        let start = ProcessInfo.processInfo.systemUptime
        let process = Process()
        process.executableURL = URL(fileURLWithPath: osascriptPath)
        process.arguments = ["-e", script]
        process.environment = utf8Environment()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outPipe
        process.standardError = errPipe
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            Debug.log("finder fetch: osascript failed to start: \(error.localizedDescription)")
            return .failed(status: -1, stderr: error.localizedDescription)
        }
        // Each pipe is read to its end on its own thread, so a full pipe never stalls osascript.
        let drained = DispatchGroup()
        let outData = drain(outPipe, into: drained)
        let errData = drain(errPipe, into: drained)
        let deadline = DispatchTime.now() + FinderFolderTuning.osascriptTimeout
        guard exited.wait(timeout: deadline) == .success, drained.wait(timeout: deadline) == .success else {
            stop(process, exited: exited)
            Debug.log("finder fetch: osascript timed out after \(elapsedMs(since: start)) ms, stopped")
            return .timedOut
        }
        let errors = String(decoding: errData.get() ?? Data(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let status = process.terminationStatus
        guard process.terminationReason == .exit, status == EXIT_SUCCESS else {
            Debug.log("finder fetch: osascript exited \(status) after \(elapsedMs(since: start)) ms: \(errors)")
            if errors.contains(String(OSStatus(errAEEventNotPermitted))) { return .denied }
            return .failed(status: status, stderr: errors)
        }
        guard let output = String(data: outData.get() ?? Data(), encoding: .utf8) else {
            let message = "osascript output is not valid UTF-8"
            Debug.log("finder fetch: \(message) (\(outData.get()?.count ?? 0) bytes)")
            return .failed(status: status, stderr: message)
        }
        // osascript ends the output with "\n" after the last row separator; `parseRows` skips
        // that one-field chunk.
        let rows = FinderOrder.parseRows(output)
        Debug.log("finder fetch: \(rows.count) row(s) in \(elapsedMs(since: start)) ms")
        return .rows(rows)
    }

    /// Our environment, with UTF-8 as the CF default and file-system encoding.
    private static func utf8Environment() -> [String: String] {
        // osascript encodes stdout per __CF_USER_TEXT_ENCODING, not LANG; force UTF-8 so non-ASCII folder names survive.
        var environment = ProcessInfo.processInfo.environment
        environment["__CF_USER_TEXT_ENCODING"] = String(format: "0x%X:0x8000100:0x8000100", getuid())
        if environment["LANG"] == nil { environment["LANG"] = "en_US.UTF-8" }
        return environment
    }

    /// Keeps the target descriptor alive while the C call reads its `aeDesc`.
    private static func determine(askUserIfNeeded: Bool) -> OSStatus {
        let target = NSAppleEventDescriptor(bundleIdentifier: finderBundleID)
        return withExtendedLifetime(target) {
            AEDeterminePermissionToAutomateTarget(target.aeDesc, AEEventClass(typeWildCard),
                                                  AEEventID(typeWildCard), askUserIfNeeded)
        }
    }

    private static func classify(_ status: OSStatus) -> FinderPermission {
        switch status {
        case OSStatus(noErr): return .granted
        case OSStatus(procNotFound): return .finderNotRunning
        case OSStatus(errAEEventNotPermitted): return .denied
        case OSStatus(errAEEventWouldRequireUserConsent): return .consentNeeded
        default: return .other(status)
        }
    }

    /// Reads the pipe to its end on a background queue; `group` is left once it is done.
    private static func drain(_ pipe: Pipe, into group: DispatchGroup) -> Slot<Data> {
        let slot = Slot<Data>()
        let handle = pipe.fileHandleForReading
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            slot.set((try? handle.readToEnd()) ?? Data())
            group.leave()
        }
        return slot
    }

    private static func stop(_ process: Process, exited: DispatchSemaphore) {
        guard process.isRunning else { return }
        process.terminate()
        if exited.wait(timeout: .now() + FinderFolderTuning.osascriptKillGrace) == .timedOut, process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
    }

    private static func elapsedMs(since start: TimeInterval) -> Int {
        Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
    }
}

/// Hands one value from a worker queue to a waiter that may already have given up.
private final class Slot<Value> {
    private let lock = NSLock()
    private var value: Value?

    func set(_ newValue: Value) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> Value? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
