//
//  ForkContractTests.swift
//  Hammerspoon 2Tests
//
//  Fork-only. The names this fork's one consumer (vibecast) calls, pinned against the real
//  bridge. Most of its call sites are optional-chained, so a member that goes missing does not
//  throw there: a feature silently stops. This suite is where a rename, by upstream or by the
//  fork, shows up first.
//
//  The lists are what vibecast uses, not everything a module exports. When vibecast starts or
//  stops using a native member, change the list in the same change.
//

import Testing
import AppKit
import Foundation
import JavaScriptCore
import JavaScriptCoreExtras
import ObjectiveC
@testable import Hammerspoon_2

@Suite("Fork contract tests")
@MainActor
struct ForkContractTests {
    /// Functions vibecast calls on a module, by the module's name on `hs`
    static let moduleFunctions: [String: [String]] = [
        // Upstream modules, upstream's own members
        "application": ["frontmost", "runningApplications", "matchingBundleID", "fromPID", "launchOrFocus", "on", "off"],
        "audiodevice": ["allInputDevices"],
        "ax": ["applicationElement", "windowElement", "elementAtPoint", "systemWideElement", "focusedElement", "findByRole"],
        "canvas": ["create"],
        "eventtap": ["isSecureInputEnabled", "secureInputPID"],
        "fs": ["read", "write", "append", "exists", "isFile", "isSymlink", "copy", "move", "deletePath", "mkdir",
               "currentDir", "pathToAbsolute", "tempDirectory", "homeDirectory", "attributes", "symlink", "readlink", "list"],
        "hashing": ["sha256"],
        "hotkey": ["bind", "getKeyCodeMap", "getModifierMap"],
        "keycodes": ["currentSourceID", "setSourceID", "on", "off"],
        "menubar": ["create"],
        "mouse": ["absolutePosition", "setAbsolutePosition"],
        "notify": ["show"],
        "osascript": ["applescript", "javascript", "applescriptSync"],
        "pasteboard": ["readString", "readURL", "readImage", "readData", "writeString", "writeURL",
                       "writeImage", "writeData", "writeObjects", "types", "clear"],
        "permissions": ["checkAccessibility", "checkInputMonitoring", "checkNotifications", "checkCalendars",
                        "checkReminders", "checkBluetooth", "requestNotifications"],
        "power": ["preventSleep", "allowSleep", "declareActivity", "on", "off"],
        "screen": ["main", "all", "primary"],
        "task": ["create", "runAsync"],
        "timer": ["doAfter", "doEvery", "doAt", "absoluteTime"],
        "ui": ["alert"],
        "urlevent": ["openURL", "openURLWithBundle"],
        "window": ["focusedWindow", "allWindows"]
    ]

    /// Functions this fork adds to an upstream module
    static let forkAdditions: [String: [String]] = [
        "application": ["installedApps", "iconForBundleID", "killPid"],
        "fs": ["readMozLz4", "copyContents"],
        "hotkey": ["bindDoubleTap"],
        "http": ["request"],
        "httpserver": ["serve"],
        "mouse": ["setAssociated"],
        "permissions": ["checkFullDiskAccess"],
        "power": ["lockScreenImmediately"],
        "task": ["runSync"]
    ]

    /// Functions of the fork's own modules
    static let forkModules: [String: [String]] = [
        "ble": ["central"],
        "calendar": ["authorizationStatus", "listCalendars", "listEvents", "searchEvents", "createEvent", "updateEvent", "deleteEvent"],
        "crypto": ["sha256B64", "aesGcmEncryptB64", "aesGcmDecryptB64"],
        "host": ["idleTime"],
        "inputtap": ["make", "keyStroke", "chordStroke", "makeKeyEventWithCode", "scrollWheel", "leftClick"],
        "loginkeychain": ["get", "set", "has", "delete"],
        "memory": ["stats", "relieve"],
        "multipeer": ["session"],
        "reminders": ["authorizationStatus", "listReminderLists", "listReminders", "createReminder", "completeReminder", "deleteReminder"],
        "sqlite": ["open"],
        "switcher": ["enable", "updateTabs"],
        "text": ["toPinyin"],
        "usbserial": ["list", "open", "openFirst", "addWatcher", "removeWatcher"],
        "vision": ["recognizeText"],
        "webview": ["create"]
    ]

    /// Properties (not functions) vibecast reads on a module
    static let moduleProperties: [String: [String]] = [
        "keycodes": ["map"],
        "pasteboard": ["changeCount"]
    ]

    /// Static functions vibecast calls on the `HSImage` global: upstream's own, then the fork's additions
    static let imageStatics = ["fromPath", "fromSymbol", "fromUint8Array",
                               "fromBase64", "dimensionsOfFile", "transcodeToFileAsync", "transcodeToBase64Async"]

    /// The module class behind one of ModuleRoot's `hs.<name>` accessors, from its property type
    private static func moduleType(forAccessor name: String) -> (any HSModuleAPI.Type)? {
        guard let property = class_getProperty(ModuleRoot.self, name),
              let attributes = property_getAttributes(property) else { return nil }
        // e.g. T@"_TtC13Hammerspoon_214HSWindowModule",R,N
        let typeAttribute = String(cString: attributes).split(separator: ",").first ?? ""
        guard typeAttribute.hasPrefix("T@\""), typeAttribute.hasSuffix("\"") else { return nil }
        return NSClassFromString(String(typeAttribute.dropFirst(3).dropLast())) as? any HSModuleAPI.Type
    }

    /// Loads each module the way the app does (native object plus its `hs.<name>.js`) and
    /// returns the members that are not functions.
    private func missing(in contract: [String: [String]]) -> [String] {
        var missing: [String] = []
        for (name, members) in contract.sorted(by: { $0.key < $1.key }) {
            guard let type = Self.moduleType(forAccessor: name) else {
                missing.append("hs.\(name) (no such module)")
                continue
            }
            let harness = JSTestHarness()
            harness.loadModule(type, as: name)
            for member in members where harness.evalTypeOf("hs.\(name).\(member)") != "function" {
                missing.append("hs.\(name).\(member)")
            }
        }
        return missing
    }

    @Test("Upstream still has every member vibecast calls on its modules")
    func testUpstreamMembers() {
        let missing = missing(in: Self.moduleFunctions)
        #expect(missing.isEmpty, "Not a function on this build: \(missing.joined(separator: ", "))")
    }

    @Test("Upstream still has every property vibecast reads on its modules")
    func testUpstreamProperties() {
        var missing: [String] = []
        for (name, properties) in Self.moduleProperties.sorted(by: { $0.key < $1.key }) {
            guard let type = Self.moduleType(forAccessor: name) else {
                missing.append("hs.\(name) (no such module)")
                continue
            }
            let harness = JSTestHarness()
            harness.loadModule(type, as: name)
            for property in properties where ["undefined", "function"].contains(harness.evalTypeOf("hs.\(name).\(property)")) {
                missing.append("hs.\(name).\(property)")
            }
        }
        #expect(missing.isEmpty, "Not a property on this build: \(missing.joined(separator: ", "))")
    }

    @Test("The fork's additions to upstream modules are exported")
    func testForkAdditions() {
        let missing = missing(in: Self.forkAdditions)
        #expect(missing.isEmpty, "Not a function on this build: \(missing.joined(separator: ", "))")
    }

    @Test("The fork's own modules are registered with the members vibecast calls")
    func testForkModules() {
        let missing = missing(in: Self.forkModules)
        #expect(missing.isEmpty, "Not a function on this build: \(missing.joined(separator: ", "))")
    }

    @Test("HSImage has upstream's fromPath and the fork's static additions, and instances can encode")
    func testImageMembers() {
        let harness = JSTestHarness()
        let missing = Self.imageStatics.filter { harness.evalTypeOf("HSImage.\($0)") != "function" }
        #expect(missing.isEmpty, "Not a function on HSImage: \(missing.joined(separator: ", "))")
        #expect(harness.evalTypeOf("HSImage.prototype.encode") == "function")
    }

    @Test("The globals vibecast builds values with exist")
    func testGlobals() throws {
        let harness = JSTestHarness()
        // The fetch family is installed by JSEngine in every real context, not by the harness
        try harness.context.install([.fetch(session: .shared)])
        harness.expectTrue("(() => { const r = new HSRect(1, 2, 3, 4); return r.x === 1 && r.y === 2 && r.w === 3 && r.h === 4 })()")
        #expect(harness.evalTypeOf("Response") == "function")
        #expect(harness.evalTypeOf("Response.json") == "function")
        #expect(!harness.hasException)
    }

    /// The power events vibecast listens for that macOS posts on NSWorkspace's notification
    /// centre, each with its notification. (`hs.power.on` throws on a name the module does not
    /// know, and upstream's `WatcherEventNameTests` pins the names; this pins the delivery.)
    static let workspacePowerEvents: [(notification: NSNotification.Name, event: String)] = [
        (NSWorkspace.willSleepNotification, "systemWillSleep"),
        (NSWorkspace.didWakeNotification, "systemDidWake"),
        (NSWorkspace.willPowerOffNotification, "systemWillPowerOff"),
        (NSWorkspace.screensDidSleepNotification, "screensDidSleep"),
        (NSWorkspace.screensDidWakeNotification, "screensDidWake"),
        (NSWorkspace.sessionDidResignActiveNotification, "sessionDidResignActive"),
        (NSWorkspace.sessionDidBecomeActiveNotification, "sessionDidBecomeActive"),
    ]

    @Test("A system sleep, wake or power-off reaches a listener under the name vibecast registers")
    func testWorkspacePowerEventsReachListeners() async {
        let harness = JSTestHarness()
        harness.loadModule(HSPowerModule.self, as: "power")
        let names = "[" + Self.workspacePowerEvents.map { "'\($0.event)'" }.joined(separator: ", ") + "]"
        harness.eval("""
        globalThis.heard = []
        globalThis.listeners = {}
        for (const name of \(names)) {
            listeners[name] = () => heard.push(name)
            hs.power.on(name, listeners[name])
        }
        """)
        #expect(!harness.hasException)

        // NSWorkspace's centre is local to this process: nothing else on the Mac hears these.
        // Lock, unlock and the screen saver come on the distributed centre, where a posted
        // notification reaches every app, the installed Hammerspoon 2 included: not posted here.
        for (notification, _) in Self.workspacePowerEvents {
            NSWorkspace.shared.notificationCenter.post(name: notification, object: NSWorkspace.shared)
        }
        await harness.waitForAsync { (harness.evalInt("heard.length") ?? 0) >= Self.workspacePowerEvents.count }
        #expect(harness.evalString("heard.join(',')") == Self.workspacePowerEvents.map(\.event).joined(separator: ","))

        harness.eval("for (const name of \(names)) hs.power.off(name, listeners[name])")
        harness.expectTrue("hs.power._eventWatcherEmitter._listenerCount === 0")
        await harness.cleanup()
    }

    @Test("A module vibecast must not mistake for the fork's is still upstream's own")
    func testRenamedModulesDoNotShadowUpstream() {
        // The fork's tap, serial and keychain modules moved to new names so that these three
        // stay upstream's. If one of them ever answers to the fork's member, the names collided.
        let decoys = ["eventtap": "make", "serial": "openFirst", "keychain": "has"]
        for (name, forkMember) in decoys {
            guard let type = Self.moduleType(forAccessor: name) else {
                Issue.record("hs.\(name) is gone from upstream; the fork module can take its plain name back")
                continue
            }
            let harness = JSTestHarness()
            harness.loadModule(type, as: name)
            #expect(harness.evalTypeOf("hs.\(name).\(forkMember)") == "undefined", "hs.\(name).\(forkMember) exists: is this the fork's module under upstream's name?")
        }
    }
}
