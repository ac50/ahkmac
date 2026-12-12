import AppKit
import Foundation

enum NoticeKind: Hashable {
    case automationDenied, automationConsentPending, automationMaybeWaiting, pasteboardDenied
}

/// Spec 5.7: beeps and notices. Callable from any queue, but never called from the event-tap
/// callback. A notice does not wait for an answer.
enum Feedback {
    private static let lock = NSLock()
    private static var shown = Set<NoticeKind>()

    static func beep() {
        DispatchQueue.main.async { NSSound.beep() }
    }

    /// At most once per kind per run: `notice` at the Note level.
    static func noticeOnce(_ kind: NoticeKind) {
        lock.lock()
        let first = shown.insert(kind).inserted
        lock.unlock()
        guard first else { return }
        notice(text(kind), level: CFOptionFlags(kCFUserNotificationNoteAlertLevel))
    }

    /// Logs `message`, and when launched as an app (stderr is not a terminal, so the log goes
    /// nowhere) also shows it in a notice at `level`.
    static func notice(_ message: String, level: CFOptionFlags) {
        log(message)
        guard isatty(STDERR_FILENO) == 0 else { return }
        _ = CFUserNotificationDisplayNotice(0, level, nil, nil, nil, "ahkmac" as CFString, message as CFString, nil)
    }

    private static func text(_ kind: NoticeKind) -> String {
        switch kind {
        case .automationDenied:
            return "ahkmac is not allowed to control Finder, so finder-folder cannot read Finder's folders.\n\n"
                + "Allow it in System Settings > Privacy & Security > Automation > ahkmac > Finder, or run:\n"
                + "tccutil reset AppleEvents io.github.ac50.ahkmac\nand press the hotkey again."
        case .automationConsentPending:
            return "macOS is asking whether ahkmac may control Finder. Answer that prompt, then press the hotkey again."
        case .automationMaybeWaiting:
            return "Finder did not answer in time. If a prompt asks whether ahkmac may control Finder, "
                + "answer it, then press the hotkey again."
        case .pasteboardDenied:
            return "ahkmac is not allowed to read the clipboard. "
                + "Allow it in System Settings > Privacy & Security > Paste from Other Apps."
        }
    }
}
