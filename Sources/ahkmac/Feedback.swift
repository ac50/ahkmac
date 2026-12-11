import AppKit
import Foundation

enum NoticeKind: Hashable {
    case automationDenied, automationConsentPending, automationMaybeWaiting, pasteboardDenied
}

/// Spec 5.7: beeps and one-time notices. Callable from any queue; never blocks.
enum Feedback {
    private static let lock = NSLock()
    private static var shown = Set<NoticeKind>()

    static func beep() {
        DispatchQueue.main.async { NSSound.beep() }
    }

    /// At most once per kind per run: logs the text, and when launched as an app
    /// (stderr is not a terminal) also shows a non-blocking notice.
    static func noticeOnce(_ kind: NoticeKind) {
        lock.lock()
        let first = shown.insert(kind).inserted
        lock.unlock()
        guard first else { return }
        let message = text(kind)
        log(message)
        guard isatty(STDERR_FILENO) == 0 else { return }
        _ = CFUserNotificationDisplayNotice(0, CFOptionFlags(kCFUserNotificationNoteAlertLevel),
                                            nil, nil, nil,
                                            "ahkmac" as CFString, message as CFString, nil)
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
