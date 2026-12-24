//
//  HSSwitcherKeyHandler.swift
//  Hammerspoon 2
//
//  Fork-only. Part of hs.switcher.
//

import AppKit
import Carbon
import CoreGraphics
import Foundation

/// The keyboard of one switcher session: an event tap that turns key presses into `Intent`s for
/// the session. Every key is decided here, natively, so no key press waits on JavaScript.
///
/// - Cycling (no filter yet): it takes ctrl-tab, the arrows, escape, return, and a plain
///   letter, digit or space, which starts the filter. Every other key goes on to the focused
///   application.
/// - Filtering: it takes every key press. The keyboard is the picker's.
@MainActor
final class HSSwitcherKeyHandler {
    enum Intent: Equatable {
        case nextApp
        case prevApp
        /// ↓: the next row of the whole list, across applications
        case nextRow
        /// ↑
        case prevRow
        case commit
        case cancel
        /// Tab while filtering: give the typed text to the launcher
        case handoff
        case enterFilter(String)
        case filterAppend(String)
        case filterBackspace
    }

    private let onIntent: (Intent) -> Void
    private let commitDelay: TimeInterval

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var commitTimer: Timer?
    /// Whether ctrl is taken to be down. A session starts taking it to be, though ctrl is up
    /// again by the time its second tap is reported: so the picker stays open after ctrl-ctrl,
    /// and the next modifier change that leaves ctrl up (letting go of ctrl after ctrl-tab,
    /// usually) is what starts the commit delay.
    private var ctrlHeld = true

    /// Whether the session is filtering. The session says so through `setFilterMode`, and the
    /// handler keeps its own copy so it can decide each key without asking.
    private(set) var modeIsFilter = false

    init(commitDelayMs: Int, onIntent: @escaping (Intent) -> Void) {
        self.commitDelay = Double(commitDelayMs) / 1000.0
        self.onIntent = onIntent
        // Armed from the start as well. It commits nothing while ctrl is taken to be down, and
        // the first release of ctrl replaces it.
        armCommitTimer()
    }

    func setFilterMode(_ isFilter: Bool) {
        modeIsFilter = isFilter
    }

    /// Starts taking key presses.
    /// - Returns: false if the event tap couldn't be created, which is what happens without
    ///   the Accessibility permission
    func install() -> Bool {
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.flagsChanged.rawValue)
        let port = unsafe CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: HSSwitcherKeyHandler.tapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        )
        guard let port else {
            AKError("hs.switcher: could not create its event tap. An event tap that can take key presses needs the Accessibility permission.")
            return false
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        tap = port
        runLoopSource = source
        return true
    }

    func stop() {
        commitTimer?.invalidate()
        commitTimer = nil
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let runLoopSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
            }
            self.tap = nil
            self.runLoopSource = nil
        }
    }

    // MARK: - Events

    // The tap's source is on the main run loop, so this is always called on the main thread.
    // `userInfo` is unretained: the session keeps the handler until it has called stop().
    private static let tapCallback: CGEventTapCallBack = { _, type, event, userInfo in
        guard let userInfo = unsafe userInfo else {
            return unsafe Unmanaged.passUnretained(event)
        }
        let handler = unsafe Unmanaged<HSSwitcherKeyHandler>.fromOpaque(userInfo).takeUnretainedValue()
        return unsafe handler.handle(type: type, event: event)
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        // macOS turns a tap off when it is slow to answer, or on some user input. Turn it back on.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return unsafe Unmanaged.passUnretained(event)
        }
        let consume = decide(
            type: type,
            keyCode: Int(event.getIntegerValueField(.keyboardEventKeycode)),
            flags: event.flags,
            characters: Self.characters(of: event)
        )
        return unsafe consume ? nil : Unmanaged.passUnretained(event)
    }

    /// Decides one event, telling the session what it means.
    /// - Parameters:
    ///   - type: The event's type. Only `.keyDown` and `.flagsChanged` mean anything.
    ///   - keyCode: The virtual key code, for a key press
    ///   - flags: The modifiers down
    ///   - characters: What the key press types, for a key press
    /// - Returns: true to keep the event from the focused application, false to let it through
    func decide(type: CGEventType, keyCode: Int, flags: CGEventFlags, characters: String) -> Bool {
        switch type {
        case .flagsChanged:
            updateModifierState(flags: flags)
            // A modifier change is never kept back
            return false
        case .keyDown:
            return decideKeyDown(keyCode: keyCode, flags: flags, characters: characters)
        default:
            return false
        }
    }

    private func updateModifierState(flags: CGEventFlags) {
        let isCtrlDown = flags.contains(.maskControl)
        if isCtrlDown && !ctrlHeld {
            ctrlHeld = true
            commitTimer?.invalidate()
            commitTimer = nil
        } else if !isCtrlDown && ctrlHeld {
            ctrlHeld = false
            if !modeIsFilter {
                armCommitTimer()
            }
        }
    }

    private func decideKeyDown(keyCode: Int, flags: CGEventFlags, characters: String) -> Bool {
        switch keyCode {
        case kVK_Escape:
            onIntent(.cancel)
            return true
        case kVK_LeftArrow:
            onIntent(.prevApp)
            return true
        case kVK_RightArrow:
            onIntent(.nextApp)
            return true
        case kVK_UpArrow:
            onIntent(.prevRow)
            return true
        case kVK_DownArrow:
            onIntent(.nextRow)
            return true
        default:
            break
        }
        // Tab with ctrl held moves between applications, backwards with shift
        if keyCode == kVK_Tab && flags.contains(.maskControl) {
            onIntent(flags.contains(.maskShift) ? .prevApp : .nextApp)
            return true
        }
        // Plain tab while filtering hands the typed text to the launcher. (ctrl-tab, above,
        // still moves between applications.)
        if keyCode == kVK_Tab && modeIsFilter {
            onIntent(.handoff)
            return true
        }
        if keyCode == kVK_Return || keyCode == kVK_ANSI_KeypadEnter {
            onIntent(.commit)
            return true
        }

        if modeIsFilter {
            if keyCode == kVK_Delete {
                onIntent(.filterBackspace)
            } else if let scalar = characters.unicodeScalars.first, scalar.value >= 0x20 {
                // Anything but a control character is typed into the filter
                onIntent(.filterAppend(characters))
            }
            // While filtering, every key press is the picker's
            return true
        }

        // Cycling: a plain ASCII letter, digit or space (without cmd or option) starts the filter
        let blockingModifiers: CGEventFlags = [.maskCommand, .maskAlternate]
        if flags.isDisjoint(with: blockingModifiers),
           characters.count == 1,
           let scalar = characters.unicodeScalars.first,
           scalar.isASCII,
           CharacterSet.alphanumerics.contains(scalar) || scalar == " " {
            onIntent(.enterFilter(characters))
            return true
        }
        return false
    }

    private static func characters(of event: CGEvent) -> String {
        var length = 0
        var buffer = [UniChar](repeating: 0, count: 4)
        unsafe event.keyboardGetUnicodeString(maxStringLength: 4, actualStringLength: &length, unicodeString: &buffer)
        guard length > 0 else { return "" }
        return unsafe String(utf16CodeUnits: buffer, count: length)
    }

    // MARK: - Commit timer

    /// Commits `commitDelay` from now, unless ctrl is down again by then or the user has
    /// started to filter.
    private func armCommitTimer() {
        commitTimer?.invalidate()
        commitTimer = Timer.scheduledTimer(withTimeInterval: commitDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if !self.ctrlHeld && !self.modeIsFilter {
                    self.onIntent(.commit)
                }
            }
        }
    }
}
