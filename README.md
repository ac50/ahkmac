# ahkmac

A tiny AutoHotkey-style key remapper and text expander for macOS.
Single binary, no dependencies, configured by one text file.

## Features

- **Key remapping** — `opt+j :: down`; targets may carry modifiers
  (`opt+e :: cmd+right`). Extra modifiers pass through, so with
  `opt+j :: down` pressing `opt+shift+j` yields `shift+down`.
- **Text expansion** — `"btw" => "by the way"` fires after a
  space/enter/punctuation; `*"@@" => "you@example.com"` fires immediately.
- **App scoping** — `[com.google.Chrome]` restricts the rules below it to
  that app; `apps name = id, id` names a reusable set for a `[name]`
  section; `[!name]` inverts (everywhere except); `[*]` returns to global.
- **Macros** — `macro name { key/text/sleep/run }` defines a named action
  sequence; bind it from a keymap (`:: macro name`) or a hotstring
  (`=> macro name`).
- **Finder folder jump** — `ctrl+g :: finder-folder` jumps an Open/Save
  dialog to the folder shown in Finder; press again to cycle through
  Finder windows and tabs.

## Install

**Apple Silicon (arm64):** Download `ahkmac-arm64` from [Releases](../../releases):

```sh
chmod +x ahkmac-arm64
xattr -d com.apple.quarantine ahkmac-arm64   # unsigned binary
```

For app bundle, download `ahkmac.app.zip` from Releases, unzip, and drop `ahkmac.app` into `/Applications`.

**Intel:** Build from source on a Mac: `swift build -c release`.

## Usage

```sh
cp examples/ahkmac.conf ~/.config/ahkmac.conf
./ahkmac                  # uses ~/.config/ahkmac.conf
./ahkmac my.conf          # explicit config path
./ahkmac --check my.conf  # just validate the config
./ahkmac --apps           # list running apps and their bundle IDs
./ahkmac --debug          # log finder-folder probing, jumps and permission checks to stderr
./ahkmac --jump-method=ax      # finder-folder: only write the path via Accessibility
./ahkmac --jump-method=paste   # finder-folder: paste instead of writing via Accessibility
```

ahkmac needs the **Accessibility** permission
(System Settings → Privacy & Security → Accessibility). When run from a
terminal, the permission is attached to the terminal app; to avoid that,
use the app bundle below.

Reload the config without restarting: `pkill -HUP ahkmac`.

## Run as an app (no terminal)

Download `ahkmac.app.zip` from Releases, unzip, and drop `ahkmac.app` into
`/Applications`. Double-click to run — it stays in the background (no Dock
icon) and the Accessibility permission is granted to **ahkmac** itself,
not your terminal.

- First launch: the app is unsigned, so right-click → Open (on macOS 15
  you may also need System Settings → Privacy & Security → Open Anyway).
- Grant the Accessibility prompt; ahkmac starts working within a couple
  of seconds — no relaunch needed.
- Config errors show up as dialog boxes instead of terminal output.
- Start at login: System Settings → General → Login Items → add ahkmac.
- Quit: Activity Monitor, or `pkill ahkmac`.

### Nothing happens after launch?

Almost always a stale Accessibility grant: the entry in the list no
longer matches the binary (typical after an upgrade — the ad-hoc code
signature changes between releases, and macOS also relocates unsigned
apps launched straight from Downloads). ahkmac then waits silently for
a permission that never arrives.

**Fix: quit ahkmac first (`pkill -x ahkmac`), then in System Settings →
Privacy & Security → Accessibility, remove ahkmac with the "−" button and
add it back** (toggling the checkbox is not always enough), then
relaunch. To see what ahkmac is doing, relaunch it with logging
redirected to a file:

```sh
pkill -x ahkmac; open --stderr ~/ahkmac-debug.log /Applications/ahkmac.app --args --debug
tail -f ~/ahkmac-debug.log
```

`open` reuses a running instance and ignores `--args`, hence the `pkill`
(or use `open -n`). Don't run the inner binary directly from a terminal
for this: permissions are then checked against the terminal app, not
ahkmac, so what you see is misleading.

### If your Mac stops accepting keys or clicks

Always quit ahkmac (`pkill -x ahkmac`) before you remove or switch off
its Accessibility entry. If the permission goes away while ahkmac is
running, macOS can leave ahkmac's keyboard hook in place and drop every
key press system-wide (macOS bug FB24619068). This version of ahkmac
notices a removed permission within a few seconds, releases the
keyboard and quits with a notice; the keyboard may still be
unresponsive for about 1–2 s in that moment. Mouse clicks are only
watched now, never held up. After you add ahkmac back to
Accessibility, open ahkmac again: it does not restart by itself.

If input stays dead (an older ahkmac, or the check missed it), you
don't need to reboot: from another device, `ssh` into the Mac (Remote
Login must already be on, under System Settings → General → Sharing)
and run `pkill -x ahkmac`. For the bare binary use its file name, e.g.
`pkill -x ahkmac-arm64`. If clicks still work, Activity Monitor →
ahkmac → Force Quit does the same.

## Config reference

```
# comment
source :: target                 key remap, chord = [mod+]*key
"trigger" => "replacement"       hotstring, fires on end char (kept)
*"trigger" => "replacement"      hotstring, fires immediately

apps name = id, id, ...          named set of bundle IDs
[bundle.id]                      section: rules below apply only in that app
[name]                           section: rules below apply only in that apps set
[!name]                          section: rules below apply everywhere except that set
[*]                              section: back to global scope (the default)

macro name {                     named, reusable action sequence
    key chord                      synthesize a key chord
    text "…"                       type literal text
    sleep ms                       pause 0–10000 ms
    run "shell command"            run via /bin/sh -c, async, fire-and-forget
}
source :: macro name             keymap bound to a macro
source :: finder-folder          jump an Open/Save dialog to Finder's folder
"trigger" => macro name          hotstring bound to a macro
```

- Modifiers: `cmd` `opt`/`alt` `ctrl` `shift` `fn`
- Keys: `a`–`z` `0`–`9` `up` `down` `left` `right` `space` `tab`
  `enter`/`return` `esc` `delete` `forwarddelete` `home` `end` `pageup`
  `pagedown` `f1`–`f20` `minus` `equal` `leftbracket` `rightbracket`
  `backslash` `semicolon` `quote` `comma` `period` `slash` `grave`
- String escapes: `\"` `\\` `\n` `\t`, plus `\-` `\.` `\!` … for any
  end character (see below)
- Errors are reported with line numbers; duplicate sources/triggers are
  rejected.

### Finder folder jump

```
ctrl+g :: finder-folder
```

Bind any chord (`[app]` sections apply as usual).

- In an Open/Save dialog (standalone window or sheet), the key jumps the
  dialog to the folder of the tab currently shown in the frontmost Finder
  window. When Finder is on another desktop (Space), ahkmac uses the
  tabs it last saw while you were working in Finder: switch tabs in
  Finder itself, then go to the dialog. If ahkmac has not seen Finder
  since it started, the order may follow Finder's scripting order (the
  order the tabs were opened).
- Press again in the same dialog to move on: first to the shown tab of
  each other Finder window (front to back), then to the background tabs
  (window by window, in tab-bar order starting right of the shown tab),
  then to minimized windows and windows on other Spaces. Each folder
  comes once, and the cycle wraps around. A newly opened dialog always
  starts from the first target; only repeated presses in the same open
  dialog continue the cycle.
- Outside a dialog the key passes through unchanged, so whatever it
  normally does (e.g. Ctrl+G in a terminal) still works, with two
  exceptions:
  - Until calibration restricts detection to the Open/Save panels' own
    identifiers, some other sheets (e.g. "Save changes?") and
    dialog-style windows also count as dialogs. There the key is
    swallowed, ⌘⇧G is sent to that window (running whatever ⌘⇧G does in
    that app) and you hear a beep. Exclude such apps by binding the key
    in a `[!…]` section instead of globally:
    ```
    apps nojump = com.example.app
    [!nojump]
    ctrl+g :: finder-folder
    ```
  - Within 1.5 s after a press, further presses in the same app are
    swallowed and merged into that jump, even if you left the dialog.
- Chinese and spaced paths work, including with a Chinese input method.
- Normally the clipboard is not touched: the path is written straight
  into the Go to Folder field. Only if that fails does ahkmac fall back to
  pasting, then restores the clipboard. Data the source app provided
  directly is restored byte for byte; lazily provided data and types whose
  meaning depends on the source app (Word links/fields/OLE, file promises)
  may be lost, as with any clipboard-restoring tool. If the clipboard
  holds content a password manager marked concealed
  (`org.nspasteboard.ConcealedType`), it is cleared instead of restored.

Flags: `--debug` logs dialog probing and jumps to stderr;
`--jump-method=ax` or `--jump-method=paste` forces how the path is sent
(default: write via Accessibility, paste as fallback).

**Permissions**

- **Accessibility** — already required (AX reads and synthesized keys).
- **Automation → Finder** — macOS asks on first use; the press that
  triggers the prompt is abandoned, so answer it and press again. The
  Automation pane has no +/− buttons, only switches for existing entries.
  If the entry is missing, the switch has no effect, or you denied it and
  want to be asked again, run
  `tccutil reset AppleEvents io.github.ac50.ahkmac` (no sudo; it resets
  ahkmac's automation grants for all target apps, including apps driven by
  `run` macros via osascript), then press the hotkey again.
- **After upgrades** the ad-hoc signature changes: quit ahkmac first
  (`pkill -x ahkmac`), then remove and re-add the Accessibility entry as
  described above; the Automation grant may also stop working (whether
  macOS denies silently or asks again is undocumented) — fix it with the
  `tccutil` command.

**Troubleshooting**

- Only a beep in a dialog. The causes, most likely first:
  1. No Finder window shows a real folder (or none is open). Windows
     showing Recents, AirDrop, Network or a search are skipped; Trash and
     iCloud Drive work.
  2. Automation → Finder was denied: run
     `tccutil reset AppleEvents io.github.ac50.ahkmac` and press again.
  3. Another app (Raycast, Alfred, …) owns ⌘⇧G globally. Pressing ⌘⇧G
     by hand in the dialog shows the same.
- If the dialog is already in that folder, nothing seems to happen:
  press again to go to the next folder.
- Nothing happens when pressed right as a sheet appears: the sheet was
  still opening, the probe timed out and the key passed through. Press
  again.
- macOS 27.3 and later: the permission ahkmac needs moved from
  Accessibility to "System & App Protection Override". Grant it for all
  apps; if only some are allowed, probing fails in the others and the
  key always passes through.
- If macOS asks whether ahkmac may read the clipboard, allow it under
  Privacy & Security → Paste from Other Apps (the alert's own Allow lasts
  for one access only).
- To see what happens, use the `open --stderr` command from "Nothing
  happens after launch?" above.

CI builds attach an ad-hoc-signed `ahkmac.app.zip` as an artifact on every
push. Downloaded artifacts are quarantined:
`xattr -dr com.apple.quarantine ahkmac.app`.

### Scoping

- A `[…]` header sets the scope for every rule after it, until the next
  header or end of file. Bundle IDs match case-insensitively; find them
  with `ahkmac --apps`.
- `apps` sets and `macro` blocks are global declarations — they take
  effect regardless of which section they're written in.
- Two rules for the same key/trigger conflict only if their scopes could
  both match the same app. Same-tier conflicts (e.g. two overlapping
  `[name]` sections) are rejected at parse time; cross-tier overrides are
  legal. At runtime, among rules matching the current app, the one with
  more modifiers (or, for hotstrings, the longer trigger) wins; scope tier
  (`[bundle.id]`/`[name]` > `[!name]` > global) only breaks ties on that —
  a global `cmd+opt+r :: X` still beats an app-scoped `opt+r :: Y`.

### Macros

- A macro-bound keymap or hotstring runs the named `macro` block instead
  of emitting a chord or replacement text.
- Holding a macro-bound hotkey down does not re-run the macro — key
  autorepeat is ignored.
- A macro-bound hotstring in end-char mode swallows the end character
  (it is not retyped), unlike a text hotstring, which reposts it.
- `run` failures (launch error or non-zero exit) are only logged to
  stderr — invisible when running as an app bundle.

### End characters and escaping

These characters end a word and make default-mode hotstrings fire:

```
space  tab  enter    - ( ) [ ] { } ' : ; " / \ , . ? !
```

Because they *mean* "fire now", writing one **unescaped** inside a trigger
is almost always a mistake, so the parser rejects it:

```
"e-mail" => "…"     error: unescaped end character '-' in trigger (write '\-')
"e\-mail" => "…"    OK — fires after e-mail + end char
*"btw\." => "…"     OK — fires the moment you type the final '.'
```

Whitespace can never appear in a trigger. A default-mode trigger that
*ends* with punctuation (like `"btw\."`) still needs one more end char
after it to fire — if you want it to fire on the `.` itself, use the
immediate `*` form as shown above.
