//
//  DoubleTapDetector.swift
//  Hammerspoon 2
//
//  Fork-only. Recognises a double tap of one bare modifier key. `hs.hotkey.bindDoubleTap` uses it
//  with a JavaScript callback, and `hs.switcher` with a native one.
//

import AppKit
import Foundation

/// Where a `DoubleTapDetector` gets its events: every modifier change and every key press,
/// whichever application they are going to.
@MainActor
protocol DoubleTapEventSource: AnyObject {
    /// Starts delivering each event's type and modifier flags to `handler`, on the main thread
    func start(_ handler: @escaping @MainActor (NSEvent.EventType, NSEvent.ModifierFlags) -> Void)

    /// Stops delivering events. Safe to call when not started.
    func stop()
}

/// The event source a detector uses unless it is given another: a global `NSEvent` monitor for
/// events going to other applications and a local one for events going to Hammerspoon. The
/// monitors only observe, they can't change or swallow an event.
@MainActor
final class DoubleTapKeyMonitors: DoubleTapEventSource {
    private var monitors: [Any] = []

    func start(_ handler: @escaping @MainActor (NSEvent.EventType, NSEvent.ModifierFlags) -> Void) {
        stop()
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown]
        let global = NSEvent.addGlobalMonitorForEvents(matching: mask) { event in
            let (type, flags) = (event.type, event.modifierFlags)
            // AppKit calls event monitors on the main thread
            MainActor.assumeIsolated { handler(type, flags) }
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: mask) { event in
            let (type, flags) = (event.type, event.modifierFlags)
            MainActor.assumeIsolated { handler(type, flags) }
            return event
        }
        monitors = [global, local].compactMap { $0 }
    }

    func stop() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
    }
}

/// Detects a double tap of one bare modifier key: pressed, released, pressed again within
/// `window` of that release, and released, with no other key pressed and no other modifier held
/// along the way. The callback runs after the second release.
@MainActor
final class DoubleTapDetector {
    /// The longest time between the first release and the second press
    static let window: TimeInterval = 0.3

    /// The modifiers that count. A press is bare when the detector's is the only one of these down.
    static let trackedModifiers: NSEvent.ModifierFlags = [.shift, .control, .command, .option]

    private enum State {
        case idle
        case firstDown
        case firstUp(at: Date)
        case secondDown
    }

    private let modifier: NSEvent.ModifierFlags
    private let eventSource: DoubleTapEventSource
    private let onDoubleTap: @MainActor () -> Void
    private var state = State.idle

    /// - Parameters:
    ///   - modifier: The one modifier to watch: `.shift`, `.control`, `.command` or `.option`
    ///   - eventSource: Where the events come from. Tests pass their own, because the default
    ///     one watches the real keyboard.
    ///   - onDoubleTap: Called on the main queue's next turn after each double tap, so it never
    ///     runs inside the event monitor that saw the second release
    init(modifier: NSEvent.ModifierFlags,
         eventSource: DoubleTapEventSource = DoubleTapKeyMonitors(),
         onDoubleTap: @escaping @MainActor () -> Void) {
        self.modifier = modifier
        self.eventSource = eventSource
        self.onDoubleTap = onDoubleTap
    }

    func start() {
        eventSource.start { [weak self] type, flags in
            self?.feed(eventType: type, flags: flags.intersection(Self.trackedModifiers), now: Date())
        }
    }

    func stop() {
        eventSource.stop()
        state = .idle
    }

    /// Advances the state machine by one event.
    /// - Parameters:
    ///   - eventType: `.flagsChanged` or `.keyDown`
    ///   - flags: The modifiers down after the event, already limited to `trackedModifiers`
    ///   - now: When the event happened
    /// - Returns: Whether the event completed a double tap. The callback has then been queued.
    @discardableResult
    func feed(eventType: NSEvent.EventType, flags: NSEvent.ModifierFlags, now: Date) -> Bool {
        if eventType == .keyDown {
            state = .idle
            return false
        }
        let isOurModifierOnly = flags == modifier
        let isOurModifierDown = flags.contains(modifier)
        let allUp = flags.isEmpty

        // A first tap that has gone stale is forgotten BEFORE this event is judged, so the event
        // takes part as the start of a new tap instead of being dropped. It matters for the
        // switcher's ctrl×2: after a commit the user is in another app for seconds, and the
        // next ctrl press has to count as the first of the new double tap, or the switcher
        // would need a third tap to open.
        if case .firstUp(let releasedAt) = state, now.timeIntervalSince(releasedAt) > Self.window {
            state = .idle
        }

        switch state {
        case .idle:
            if isOurModifierOnly { state = .firstDown }
        case .firstDown:
            state = allUp ? .firstUp(at: now) : .idle
        case .firstUp:
            if isOurModifierOnly {
                state = .secondDown
            } else if !allUp {
                state = .idle
            }
        case .secondDown:
            if allUp {
                state = .idle
                let callback = onDoubleTap
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { callback() }
                }
                return true
            } else if !isOurModifierDown {
                state = .idle
            }
        }
        return false
    }
}
