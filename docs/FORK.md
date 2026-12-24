# This fork

This repository is a fork of [Hammerspoon 2](https://github.com/cmsj/Hammerspoon2). It is
upstream plus a set of additions that one JavaScript codebase, vibecast, depends on. This
file is the record of what the fork adds, why, and how to keep it mergeable. Read it before
changing anything here.

The fork was rebuilt on upstream `2.0.0-rc.3` in December 2026. Before that it was 192 commits
on a July 2026 merge-base, with fork code mixed into upstream's files; the old history is kept
on the branch `fork-before-rc3`.

## The one rule: fork code lives in fork-only files

An upstream merge conflicts only where the fork edited a file upstream also has. So the fork
edits as few of them as it can, and everything it adds is one of three shapes:

1. **A fork-only module** is its own directory under `Hammerspoon 2/Modules/` and registers
   itself on `hs` from there, with an extension of `ModuleRoot`
   (see the `// MARK: - Registration` part of `Modules/hs.host/HSHostModule.swift`).
2. **An addition to an upstream module or type** is a second `JSExport` protocol that the
   upstream class adopts in an extension, in a file named `<UpstreamFile>+Fork.swift` beside it
   (see `Modules/hs.power/HSPowerModule+Fork.swift`). JavaScriptCore exports the members of
   every `JSExport` protocol a class adopts.
3. **Shared fork helpers** are fork-only files outside the module directories
   (`Utilities/ForkJSCall.swift`, `Utilities/ForkUpdateGate.swift`, `Lifecycle/ForkLaunch.swift`).

Where the fork and upstream want the **same name for different behaviour**, upstream keeps the
name and the fork's variant gets its own. That is why this fork has `hs.inputtap` beside
upstream's `hs.eventtap`, `hs.usbserial` beside `hs.serial`, `hs.loginkeychain` beside
`hs.keychain`, and `hs.power.lockScreenImmediately()` beside `lockScreen()`.

`ForkFoundationTests` proves shapes 1 and 2 against the real JavaScriptCore bridge, and
upstream's `JSExportDocsTests` checks that every fork member is exported under its documented
name.

The generated docs follow the files: a second protocol on a module is merged into that
module's page, but a second protocol on a type (`Engine/Types`, a module's item type) becomes
a type of its own (`HSMenuBarItemFork`) or is marked `SKIP_DOCS` and left out (`HSImage`'s).
Name the file `<UpstreamFile>+Fork.swift`, never `…Module.swift`: the docs take a module's
description from the files so named.

### The edits in upstream's files

Each is a few lines and carries a `// Fork:` comment that says why. `git diff <upstream tag>
-- <file>` shows them exactly; `git diff --stat --diff-filter=M <upstream tag>` lists them all,
and that list should stay this short.

| File | Edit | Why it cannot live elsewhere |
|---|---|---|
| `Utilities/JSMenuBuilder.swift`, `Hammerspoon 2Tests/IntegrationTests/HSMenuBarIntegrationTests.swift` | `#available(macOS 27, *)` around `preferredImageVisibility` | The only macOS 27-only API in upstream; the fork still runs on macOS 26 |
| `Utilities/Sparkle.swift` | the updater is created with `ForkUpdateGate` as its delegate | The delegate can only be given at creation |
| `Lifecycle/Hammerspoon_2App.swift` | `ForkLaunch.prepare()` first in `App.init` | Must run before anything opens files |
| `Utilities/Logging.swift` | `privacy: .public` on the log calls | The unified log otherwise shows `<private>` |
| `Engine/ModuleRoot.swift` | `getOrCreate(name:type:)` is internal, not private | Fork modules register through it |
| `Modules/hs.hotkey/HSHotkeyModule.swift` | `shutdown()` also unbinds the double taps | An extension has no other way into `shutdown()` |
| `Modules/hs.http/HSHTTPModule.swift`, `Modules/hs.httpserver/HSHTTPServerModule.swift` | `shutdown()` also ends the fork's requests and servers | Same |
| `Modules/hs.task/HSTask.swift` | a finished task closes its pipes; no strong `self` off the main thread | A fix inside upstream's functions: upstream leaks three descriptors per finished task (`HSTaskForkTests` measures it) |
| `scripts/check-object-lifetimes.js` | an allow-list block of its own for `hs.switcher`'s internal records | The check has one list |
| `Hammerspoon-2-Info.plist` | `HS2SourceCommit`, `HS2BuildDate`, `NSAllowsLocalNetworking`, `NSBonjourServices` | Info.plist keys |
| `.gitignore` | fleet build output, local signing file | |
| `CLAUDE.md` | one line at the top that points here | |

## What the fork adds

Modules of its own:

| Module | What it is for |
|---|---|
| `hs.inputtap` | An event tap whose callback can swallow or replace events, and key, chord, scroll and click synthesis. Upstream's `hs.eventtap` is untouched beside it |
| `hs.usbserial` | USB serial ports opened exclusively, with raw termios and control lines left alone (upstream's `hs.serial` drives DTR and RTS on open), and a hotplug watcher |
| `hs.loginkeychain` | Secrets by account name in the login keychain, read synchronously. Upstream's `hs.keychain` is another store (data protection keychain, asynchronous, needs an entitlement) |
| `hs.webview` | A web page in a window of its own: panels, overlays, snapshots, a message bridge |
| `hs.switcher` | A native window and tab switcher opened by ctrl pressed twice |
| `hs.calendar`, `hs.reminders` | EventKit, on an event store that follows a permission grant (`docs/adr`, `CONTEXT.md`) |
| `hs.sqlite` | Synchronous SQLite |
| `hs.crypto` | AES-256-GCM with a key derived from a passphrase |
| `hs.ble`, `hs.multipeer` | A Bluetooth LE central for one relay service; an encrypted MultipeerConnectivity link |
| `hs.vision` | Text recognition with the corners and angle of each line |
| `hs.text` | `toPinyin` |
| `hs.memory` | The app's memory footprint, and a way to shrink it |
| `hs.host` | `idleTime()` |

Additions to upstream modules and types (each in a `+Fork.swift` file beside the upstream one):
`hs.application.installedApps`, `iconForBundleID`, `killPid` · `hs.fs.readMozLz4`,
`copyContents` · `hs.hotkey.bindDoubleTap` · `hs.http.request` · `hs.httpserver.serve` (a
fetch-style server bound to one address; handlers return the standard `Response`) ·
`hs.mouse.setAssociated` · `hs.permissions.checkFullDiskAccess` ·
`hs.power.lockScreenImmediately` · `hs.task.runSync` · a menu bar item's `frame()` ·
`HSImage.fromBase64`, `dimensionsOfFile`, `transcodeToFileAsync`, `transcodeToBase64Async` and
an image's `encode`.

Where upstream offers the same capability, the fork uses upstream's and has nothing of its
own: `hs.window`, `hs.ax`, `hs.ui`, the menu bar item, the application, power and keycodes
events (`on`/`off`), the CommonJS loader, the permissions panel, the app icon.

`ForkContractTests` pins, against the real bridge, every native name the consumer calls, and
that a system sleep, wake or power-off posted on NSWorkspace's centre reaches a listener under
the event name the consumer registers.

## Building

Upstream's project file is unchanged. What a fork build needs is passed on the command line:

```sh
xcodebuild -scheme Release -destination 'platform=macOS' \
  -skipPackagePluginValidation -skipMacroValidation \
  MACOSX_DEPLOYMENT_TARGET=26.0 CLANG_COVERAGE_MAPPING=NO ENABLE_CODE_COVERAGE=NO build
```

- `-skipPackagePluginValidation`: the SwiftLint build plugin otherwise stops an unattended
  build to ask for approval.
- `MACOSX_DEPLOYMENT_TARGET=26.0`: upstream targets macOS 27. Set in the project it would not
  reach the Swift packages (`swift-mqtt` declares 27 itself); on the command line it does.
- The two coverage settings: upstream's Release scheme instruments every build (a 21 MB
  executable with `__llvm_prf` sections against 14 MB without).
- The Release build generates the API docs with node and npm, and fails if that fails. Every
  exported member needs a `///` comment or a `SKIP_DOCS` marker.

`./build-local.sh` builds a locally signed Development app from a git-ignored
`Signing.local.xcconfig`. It signs Apple Development: fine on one Mac, wrong for the fleet,
whose privacy grants are bound to the Developer ID signature. The fleet build and deploy tool
is `scripts/hs2-fleet.sh` in the vibecast repository; it is the only way a fleet Mac gets a
new build.

**This fork never updates itself.** `ForkUpdateGate` refuses every Sparkle check, so upstream's
update feed is never read. An update from it would install upstream's app under another
signature: every privacy grant gone, every fork module gone.

## Tests

The test host is the app itself, running on the Mac in front of you beside the installed
build. Run single suites (`-only-testing:"Hammerspoon 2Tests/<Suite>"`, with
`-parallel-testing-enabled NO`), never the whole plan on a Mac someone is using: some suites
post real key events, write the pasteboard, or raise permission prompts.

## Notes for working on fork code

- **Loading a change.** A new binary or an edited JavaScript config takes effect when the app
  is relaunched (`osascript -e 'tell application "Hammerspoon 2" to quit'`, then open it).
  Bundle identifier: `net.tenshu.Hammerspoon-2`.
- **Optional scalar parameters.** A JavaScript `null` or `undefined` passed positionally into
  a bare `@objc String?` parameter arrives as the string `"null"` or `"undefined"`, not nil.
  (It shipped a bug: every non-recurring `hs.calendar` change failed.) Declare an optional
  JS-visible parameter as `JSValue` and test `isNull`/`isUndefined`, as
  `HSCalendarModule.bridgedOptional` does.
- **Checking a web view without a person at the screen.** `wv.snapshotToPNG(path, (ok, err)
  => …)` renders through `WKWebView.takeSnapshot` in the web process and needs no Screen
  Recording permission. Snapshot after the page has painted. An AppKit `cacheDisplay` of a
  `WKWebView` comes back blank once WebKit composites out of process: do not reintroduce it.
- **Transparent always-on-top web views.** The window server drops a fully clear surface from
  its visible set, and WebKit then suspends the page: scripts run, nothing paints, snapshots
  are blank. Such a web view needs `.keepsRenderingWhenInactive(true)`.

## Merging upstream

1. `git fetch upstream && git merge upstream/main` (or rebase the fork commits). Conflicts can
   only be in the files of the table above.
2. Build with the command above. New upstream code that needs macOS 27 shows up here as an
   availability error: guard it.
3. If upstream now has a name a fork module uses, rename the fork's (see the rule). If upstream
   now does what a fork addition does, delete the fork's and move vibecast to upstream's.
4. Run `ForkFoundationTests`, `ForkContractTests`, `ForkUpdateGateTests`, `JSExportDocsTests`
   and the fork module suites.
