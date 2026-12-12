import AhkMacCore
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

let version = "0.6.0"
let usage = """
usage: ahkmac [--check] [--apps] [--debug] [--jump-method=ax|paste] [--help] [--version] [config-path]

AutoHotkey-style key remapper and text expander for macOS.
Default config path: ~/.config/ahkmac.conf

  --check    parse the config and exit without starting the event tap
  --apps     list running GUI apps with their bundle IDs
  --debug    log finder-folder probing and jumps to stderr
  --jump-method=ax|paste  force how finder-folder sends the path (default: ax, paste as fallback)

Send SIGHUP to reload the config while running.
"""

func loadConfig(atPath path: String) throws -> Config {
    let text = try String(contentsOfFile: path, encoding: .utf8)
    return try ConfigParser.parse(text)
}

func fail(_ message: String) -> Never {
    log(message)
    if isatty(STDERR_FILENO) == 0 {
        // Launched from Finder: stderr goes nowhere, so surface the error visibly.
        _ = CFUserNotificationDisplayAlert(0, CFOptionFlags(kCFUserNotificationStopAlertLevel),
                                           nil, nil, nil,
                                           "ahkmac" as CFString, message as CFString,
                                           nil, nil, nil, nil)
    }
    exit(1)
}

let parsedFlags: (flags: RuntimeFlags, rest: [String])
do {
    parsedFlags = try FinderFolder.extractFlags(Array(CommandLine.arguments.dropFirst()))
} catch let error as FlagError {
    fail("\(error.message)\n\(usage)")
} catch {
    fail("\(error)\n\(usage)")
}
let flags = parsedFlags.flags
Debug.enabled = flags.debug
Debug.log("finder-folder jump method: \(flags.jumpMethod.rawValue)")

var arguments = parsedFlags.rest
if arguments.contains("--help") { print(usage); exit(0) }
if arguments.contains("--version") { print("ahkmac \(version)"); exit(0) }
if arguments.contains("--apps") {
    let rows = NSWorkspace.shared.runningApplications
        .filter { $0.activationPolicy == .regular }
        .compactMap { app in app.bundleIdentifier.map { "\($0)  \(app.localizedName ?? "")" } }
        .sorted()
    rows.forEach { print($0) }
    exit(0)
}
var checkOnly = false
if let index = arguments.firstIndex(of: "--check") {
    checkOnly = true
    arguments.remove(at: index)
}
if let flag = arguments.first(where: { $0.hasPrefix("-") }) {
    fail("unknown option '\(flag)'\n\(usage)")
}
guard arguments.count <= 1 else {
    fail("too many arguments\n\(usage)")
}
let configPath = arguments.first
    ?? NSString(string: "~/.config/ahkmac.conf").expandingTildeInPath

let config: Config
do {
    config = try loadConfig(atPath: configPath)
} catch let error as ConfigError {
    fail("\(configPath): \(error)")
} catch {
    fail("cannot read \(configPath): \(error.localizedDescription)")
}
log("\(configPath): \(config.keymaps.count) keymaps, \(config.hotstrings.count) hotstrings, \(config.macros.count) macros")
if checkOnly { exit(0) }

let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
if !AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary) {
    // Poll instead of exiting so an app-bundle launch starts working right
    // after the user grants the permission, without a manual relaunch.
    log("waiting for accessibility permission (System Settings > Privacy & Security > Accessibility)…")
    if isatty(STDERR_FILENO) == 0 {
        // Launched from Finder: without this dialog the wait is invisible.
        // A stale entry happens after upgrades — the ad-hoc signature
        // changes per release, and only remove-and-re-add rebinds it.
        _ = CFUserNotificationDisplayAlert(0, CFOptionFlags(kCFUserNotificationNoteAlertLevel),
                                           nil, nil, nil,
                                           "ahkmac" as CFString,
                                           """
                                           ahkmac needs the Accessibility permission and will start \
                                           working automatically once it is granted:

                                           System Settings > Privacy & Security > Accessibility

                                           If ahkmac is already in the list but nothing happens \
                                           (typical after an upgrade), remove it with the "-" \
                                           button and add it back.
                                           """ as CFString,
                                           nil, nil, nil, nil)
    }
    while !AXIsProcessTrusted() { sleep(2) }
}
AXWrite.setGlobalTimeout(FinderFolderTuning.axTimeout)

let remapper = Remapper(config: config, configPath: configPath,
                        frontmostApp: {
                            NSWorkspace.shared.frontmostApplication.map {
                                (pid: $0.processIdentifier, bundleID: $0.bundleIdentifier)
                            }
                        },
                        jumpMethod: flags.jumpMethod)

let eventMask: CGEventMask =
    (1 << CGEventType.keyDown.rawValue) |
    (1 << CGEventType.keyUp.rawValue) |
    (1 << CGEventType.leftMouseDown.rawValue) |
    (1 << CGEventType.leftMouseUp.rawValue) |
    (1 << CGEventType.rightMouseDown.rawValue)

guard let tap = CGEvent.tapCreate(
    tap: .cgSessionEventTap,
    place: .headInsertEventTap,
    options: .defaultTap,
    eventsOfInterest: eventMask,
    callback: { _, type, event, refcon in
        Unmanaged<Remapper>.fromOpaque(refcon!).takeUnretainedValue()
            .handle(type: type, event: event)
    },
    userInfo: Unmanaged.passUnretained(remapper).toOpaque()
) else {
    fail("failed to create event tap (is accessibility permission granted?)")
}
remapper.eventTap = tap

let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
CGEvent.tapEnable(tap: tap, enable: true)

signal(SIGHUP, SIG_IGN)
let reloadSource = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .main)
reloadSource.setEventHandler { remapper.reload() }
reloadSource.resume()

// Spec 5.8, remembered Finder state: switching to Finder (⌘Tab, Dock, a Space change) counts as
// working in Finder even without a key press or click there. The notification center keeps this
// block-based observer registered for the life of the process.
_ = NSWorkspace.shared.notificationCenter.addObserver(
    forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
) { notification in
    let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
    if app?.bundleIdentifier == FinderWindowsReader.finderBundleID { FinderSnapshot.shared.noteFinderActivity() }
}

// SIGINT/SIGTERM: the default disposition terminates the process and the
// system tears down the event tap, so no explicit handlers are needed.

log("running (send SIGHUP to reload, Ctrl-C to quit)")
CFRunLoopRun()
