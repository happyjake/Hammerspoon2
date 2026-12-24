//
//  HSApplicationInstalledAppsTests.swift
//  Hammerspoon 2Tests
//
//  Tests for the fork's additions to hs.application: installedApps(), iconForBundleID() and
//  killPid().
//
//  The scans and icons are cached for the whole process, so every suite that reads or empties
//  that cache is nested in one serialized suite: no two of these tests run at the same time.
//

import Testing
import Foundation
import JavaScriptCore
import AppKit
import CoreServices
@testable import Hammerspoon_2

@MainActor
private func makeHarness() -> JSTestHarness {
    let harness = JSTestHarness()
    harness.loadModule(HSApplicationModule.self, as: "application")
    return harness
}

/// Makes a folder to use as an extra root, in the temporary directory
private func makeRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("hs2-installedapps-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

/// Writes a minimal macOS app bundle, `<root>/<name>.app/Contents/Info.plist`, with the bundle
/// identifier `test.installedapps.<name>`. Writing one that exists changes its Info.plist in
/// place, which does not change the root folder.
private func writeApp(in root: URL, name: String = "Fixture", displayName: String? = nil,
                      extra: [String: Any] = [:]) throws {
    let contents = root.appendingPathComponent("\(name).app/Contents")
    try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
    var info: [String: Any] = [
        "CFBundleIdentifier": "test.installedapps.\(name)",
        "CFBundleName": name,
        "CFBundleShortVersionString": "1.0"
    ]
    if let displayName { info["CFBundleDisplayName"] = displayName }
    info.merge(extra) { $1 }
    let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
    try data.write(to: contents.appendingPathComponent("Info.plist"))
}

/// Writes an iOS wrapper bundle, the way the App Store installs iPhone apps on Apple silicon:
///   `<root>/<outerName>.app/Wrapper/<innerName>.app/Info.plist` (the flat iOS layout)
///   `<root>/<outerName>.app/WrappedBundle -> Wrapper/<innerName>.app`
private func writeWrapperApp(in root: URL, outerName: String, innerName: String, displayName: String,
                             withSymlink: Bool = true, iconFile: String? = nil) throws -> URL {
    let outer = root.appendingPathComponent("\(outerName).app")
    let inner = outer.appendingPathComponent("Wrapper/\(innerName).app")
    try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
    var info: [String: Any] = [
        "CFBundleIdentifier": "test.installedapps.\(innerName)",
        "CFBundleName": innerName,
        "CFBundleDisplayName": displayName
    ]
    if let iconFile {
        info["CFBundleIcons"] = ["CFBundlePrimaryIcon": ["CFBundleIconFiles": [iconFile]]]
        try Data("png".utf8).write(to: inner.appendingPathComponent("\(iconFile)@2x.png"))
    }
    let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
    try data.write(to: inner.appendingPathComponent("Info.plist"))
    if withSymlink {
        try FileManager.default.createSymbolicLink(atPath: outer.appendingPathComponent("WrappedBundle").path,
                                                   withDestinationPath: "Wrapper/\(innerName).app")
    }
    return outer
}

@MainActor
private func setRoots(_ roots: [URL], in harness: JSTestHarness) {
    harness.context.setObject(roots.map(\.path), forKeyedSubscript: "roots" as NSString)
    harness.eval("var fixture = (apps, name) => apps.find((app) => app.bundleID === 'test.installedapps.' + (name || 'Fixture'))")
}

@Suite("hs.application fork additions", .serialized)
@MainActor
struct HSApplicationInstalledAppsTests {

    // MARK: - What is listed

    @Suite("installedApps: what is listed")
    @MainActor
    struct ContentTests {
        @Test("The three members exist, and the retired one does not")
        func testMembers() {
            let harness = makeHarness()
            harness.expectTrue("typeof hs.application.installedApps === 'function'")
            harness.expectTrue("typeof hs.application.iconForBundleID === 'function'")
            harness.expectTrue("typeof hs.application.killPid === 'function'")
            harness.expectTrue("typeof hs.application.invalidateInstalledAppsCache === 'undefined'")
        }

        @Test("Lists the apps of this Mac, with or without an argument, each with the five keys of a record")
        func testShape() {
            let harness = makeHarness()
            harness.eval("var apps = hs.application.installedApps(), same = hs.application.installedApps([]), nullRoots = hs.application.installedApps(null)")
            #expect(!harness.hasException)
            harness.expectTrue("Array.isArray(apps) && apps.length > 10")
            harness.expectTrue("same === apps && nullRoots === apps")
            harness.expectTrue("apps.every((app) => Object.keys(app).sort().join(',') === 'bundleID,displayName,iconPath,name,path')")
            harness.expectTrue("apps.every((app) => typeof app.name === 'string' && typeof app.displayName === 'string')")
            harness.expectTrue("apps.every((app) => typeof app.bundleID === 'string' && app.bundleID.length > 0)")
            harness.expectTrue("apps.every((app) => typeof app.path === 'string' && app.path.endsWith('.app'))")
            harness.expectTrue("apps.every((app) => app.iconPath === null || typeof app.iconPath === 'string')")
            harness.expectTrue("new Set(apps.map((app) => app.bundleID)).size === apps.length")
        }

        @Test("Finds apps in each of the system's places", arguments: [
            "com.apple.calculator",     // /System/Applications
            "com.apple.Terminal",       // /System/Applications/Utilities
            // Since macOS 13 Safari is in the cryptex, and its /Applications symlink is hidden
            "com.apple.Safari",
            // Outside every folder that is searched: listed as a root of its own
            "com.apple.finder",
            // Moved to /System/Library/CoreServices/Applications in macOS 13
            "com.apple.keychainaccess"
        ])
        func testSystemApps(bundleID: String) {
            let harness = makeHarness()
            harness.expectTrue("hs.application.installedApps().some((app) => app.bundleID === '\(bundleID)')")
            #expect(!harness.hasException)
        }

        @Test("iconPath is the path of an icon file that exists")
        func testIconPaths() throws {
            let harness = makeHarness()
            let paths = try #require(harness.eval("hs.application.installedApps().map((app) => app.iconPath).filter((path) => path !== null)") as? [String])
            #expect(paths.count > 5)
            for path in paths {
                #expect(FileManager.default.fileExists(atPath: path), "\(path) should exist")
                #expect(path.hasSuffix(".icns") || path.hasSuffix(".png"))
            }
            let finder = harness.evalString("hs.application.installedApps().find((app) => app.bundleID === 'com.apple.finder').iconPath")
            #expect(finder == "/System/Library/CoreServices/Finder.app/Contents/Resources/Finder.icns")
        }

        @Test("An extra root is searched, with the folders directly inside it, and may be one app bundle")
        func testExtraRoots() throws {
            let root = try makeRoot()
            let single = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: single) }
            try writeApp(in: root, name: "TopLevel", displayName: "Shown Name")
            try writeApp(in: root.appendingPathComponent("Folder"), name: "OneDown")
            try writeApp(in: root.appendingPathComponent("Folder/Deeper"), name: "TwoDown")
            try writeApp(in: single, name: "Alone")
            try writeApp(in: single, name: "Neighbour")

            let harness = makeHarness()
            setRoots([root, single.appendingPathComponent("Alone.app")], in: harness)
            harness.eval("var apps = hs.application.installedApps(roots)")
            #expect(!harness.hasException)
            harness.expectTrue("fixture(apps, 'TopLevel').displayName === 'Shown Name' && fixture(apps, 'TopLevel').name === 'TopLevel'")
            harness.expectTrue("fixture(apps, 'OneDown').displayName === 'OneDown'")
            harness.expectTrue("fixture(apps, 'OneDown').path.endsWith('/Folder/OneDown.app')")
            harness.expectTrue("fixture(apps, 'TwoDown') === undefined")
            harness.expectTrue("fixture(apps, 'Alone') !== undefined && fixture(apps, 'Neighbour') === undefined")
            harness.expectTrue("fixture(apps, 'TopLevel').iconPath === null")
            // The system's apps are still there, and the fixtures are not listed without the roots
            harness.expectTrue("apps.some((app) => app.bundleID === 'com.apple.finder')")
            harness.expectTrue("fixture(hs.application.installedApps(), 'TopLevel') === undefined")
        }

        @Test("Menu bar apps are listed, apps with no user interface are not, and a broken bundle is skipped")
        func testWhichAppsAreListed() throws {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            try writeApp(in: root, name: "MenuBar", extra: ["LSUIElement": true])
            try writeApp(in: root, name: "Daemon", extra: ["LSBackgroundOnly": true])
            try writeApp(in: root, name: "OldDaemon", extra: ["NSBGOnly": true])
            try FileManager.default.createDirectory(at: root.appendingPathComponent("Broken.app"), withIntermediateDirectories: true)

            let harness = makeHarness()
            setRoots([root], in: harness)
            harness.eval("var apps = hs.application.installedApps(roots)")
            #expect(!harness.hasException)
            harness.expectTrue("fixture(apps, 'MenuBar') !== undefined")
            harness.expectTrue("fixture(apps, 'Daemon') === undefined && fixture(apps, 'OldDaemon') === undefined")
            harness.expectFalse("apps.some((app) => app.path.includes('Broken.app'))")
        }

        @Test("An iPhone app's wrapper is listed with the name and icon of the app inside it, and its own path")
        func testWrapperApp() throws {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let outer = try writeWrapperApp(in: root, outerName: "rednote", innerName: "discover", displayName: "小红书", iconFile: "AppIcon60x60")
            _ = try writeWrapperApp(in: root, outerName: "NoLink", innerName: "InnerThing", displayName: "No Link", withSymlink: false)

            let harness = makeHarness()
            setRoots([root], in: harness)
            harness.eval("var apps = hs.application.installedApps(roots), hit = fixture(apps, 'discover')")
            #expect(!harness.hasException)
            harness.expectEqual("hit.displayName", "小红书")
            harness.expectEqual("hit.name", "discover")
            // The path is the wrapper: what Finder shows and what is launched. The scan may spell
            // the temporary directory /private/var where the fixture says /var.
            let path = try #require(harness.evalString("hit.path"))
            #expect(URL(fileURLWithPath: path).resolvingSymlinksInPath().path == outer.resolvingSymlinksInPath().path)
            let iconPath = try #require(harness.evalString("hit.iconPath"))
            #expect(iconPath.hasSuffix("/rednote.app/Wrapper/discover.app/AppIcon60x60@2x.png"))
            // Without the WrappedBundle symlink, the app inside Wrapper is still found
            harness.expectTrue("fixture(apps, 'InnerThing').displayName === 'No Link'")
        }
    }

    // MARK: - The cache

    @Suite("installedApps: the cache")
    @MainActor
    struct CacheTests {
        init() {
            ApplicationInfoCache.shared.invalidate()
        }

        @Test("Until the scan is replaced, every call returns the same frozen array of frozen records")
        func testSameFrozenArray() {
            let harness = makeHarness()
            harness.eval("""
                var first = hs.application.installedApps()
                var before = JSON.stringify(first)
                var second = hs.application.installedApps([])
                var mutationRejected = false
                try { first.push({}) } catch (_) { mutationRejected = true }
                first[0].name = 'Changed'
                """)
            #expect(!harness.hasException)
            harness.expectTrue("first === second")
            harness.expectTrue("Object.isFrozen(first) && first.every(Object.isFrozen)")
            harness.expectTrue("mutationRejected && JSON.stringify(second) === before")
        }

        @Test("Each list of extra roots has its own scan, and the order of the roots decides which copy of an app is listed")
        func testRootsKeepOrderAndSeparateScans() throws {
            let a = try makeRoot()
            let b = try makeRoot()
            defer { try? FileManager.default.removeItem(at: a); try? FileManager.default.removeItem(at: b) }
            try writeApp(in: a, displayName: "From A")
            try writeApp(in: b, displayName: "From B")

            let harness = makeHarness()
            setRoots([a, b], in: harness)
            harness.eval("""
                var ab = hs.application.installedApps(roots)
                var ba = hs.application.installedApps(roots.slice().reverse())
                var plain = hs.application.installedApps()
                """)
            #expect(!harness.hasException)
            harness.expectEqual("fixture(ab).displayName", "From A")
            harness.expectEqual("fixture(ba).displayName", "From B")
            harness.expectTrue("fixture(plain) === undefined")
            harness.expectTrue("hs.application.installedApps(roots) === ab")
            harness.expectTrue("hs.application.installedApps(roots.slice().reverse()) === ba")
        }

        @Test("Two roots are not confused with one root whose path holds both")
        func testRootListsDoNotCollide() throws {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let first = root.appendingPathComponent("first")
            let second = root.appendingPathComponent("second")
            // A folder whose path is the two paths joined by a line break
            try writeApp(in: URL(fileURLWithPath: first.path + "\n" + second.path), name: "Joined")
            try writeApp(in: first, name: "Separate")

            let harness = makeHarness()
            setRoots([first, second], in: harness)
            harness.eval(#"""
                var separate = hs.application.installedApps(roots)
                var joined = hs.application.installedApps([roots.join('\n')])
                """#)
            #expect(!harness.hasException)
            harness.expectTrue("fixture(separate, 'Separate') !== undefined && fixture(separate, 'Joined') === undefined")
            harness.expectTrue("fixture(joined, 'Joined') !== undefined && fixture(joined, 'Separate') === undefined")
        }

        @Test("A scan is kept until the cache is emptied, and then a new array is made")
        func testInvalidationRescans() throws {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            try writeApp(in: root, displayName: "First")
            let harness = makeHarness()
            setRoots([root], in: harness)
            harness.eval("var before = hs.application.installedApps(roots)")

            // Changing an Info.plist in place does not change the root folder, so nothing notices
            try writeApp(in: root, displayName: "Second")
            harness.expectTrue("hs.application.installedApps(roots) === before")

            ApplicationInfoCache.shared.invalidate()
            harness.eval("var after = hs.application.installedApps(roots)")
            harness.expectTrue("after !== before")
            harness.expectEqual("fixture(after).displayName", "Second")
            harness.expectEqual("fixture(before).displayName", "First")
            #expect(!harness.hasException)
        }

        @Test("An app added to a root shows up in the next call, without waiting for the scan to expire")
        func testAddedAppAppears() async throws {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            try writeApp(in: root, name: "First")
            let harness = makeHarness()
            setRoots([root], in: harness)
            harness.eval("var apps = hs.application.installedApps(roots)")
            harness.expectTrue("fixture(apps, 'First') !== undefined && fixture(apps, 'Second') === undefined")

            try writeApp(in: root, name: "Second")
            #expect(await harness.waitForAsync(timeout: 5.0) {
                harness.evalBool("fixture(hs.application.installedApps(roots), 'Second') !== undefined") == true
            }, "A newly installed app should be listed within moments")
            #expect(!harness.hasException)
        }

        @Test("An app deleted from a root is gone from the next call")
        func testDeletedAppDisappears() async throws {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            try writeApp(in: root, name: "Keep")
            try writeApp(in: root, name: "Doomed")
            let harness = makeHarness()
            setRoots([root], in: harness)
            harness.expectTrue("fixture(hs.application.installedApps(roots), 'Doomed') !== undefined")

            try FileManager.default.removeItem(at: root.appendingPathComponent("Doomed.app"))
            #expect(await harness.waitForAsync(timeout: 5.0) {
                harness.evalBool("fixture(hs.application.installedApps(roots), 'Doomed') === undefined") == true
            }, "A deleted app should be gone within moments")
            harness.expectTrue("fixture(hs.application.installedApps(roots), 'Keep') !== undefined")
            #expect(!harness.hasException)
        }

        @Test("A scan outlives the JavaScript context that asked for it, as it must across a reload")
        func testScanSurvivesContext() throws {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            try writeApp(in: root, displayName: "First")
            autoreleasepool {
                let old = makeHarness()
                setRoots([root], in: old)
                old.eval("hs.application.installedApps(roots); void 0")
            }
            // A context that scanned again, and did not use the scan that is kept, would see this
            try writeApp(in: root, displayName: "Second")

            let harness = makeHarness()
            setRoots([root], in: harness)
            harness.eval("var cached = hs.application.installedApps(roots)")
            harness.expectEqual("fixture(cached).displayName", "First")

            ApplicationInfoCache.shared.invalidate()
            harness.eval("var refreshed = hs.application.installedApps(roots)")
            harness.expectEqual("fixture(refreshed).displayName", "Second")
            harness.expectTrue("cached !== refreshed")
            #expect(!harness.hasException)
        }

        @Test("The folders are still watched after the context that started the watch has gone")
        func testWatchSurvivesContext() async throws {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            try writeApp(in: root)
            autoreleasepool {
                let old = makeHarness()
                setRoots([root], in: old)
                old.eval("hs.application.installedApps(roots); void 0")
            }
            try writeApp(in: root, name: "Added")
            let harness = makeHarness()
            setRoots([root], in: harness)
            #expect(await harness.waitForAsync(timeout: 5.0) {
                harness.evalBool("fixture(hs.application.installedApps(roots), 'Added') !== undefined") == true
            })
            #expect(!harness.hasException)
        }

        @Test("The array a context was given does not keep that context alive")
        func testContextIsReleased() {
            weak var control: JSContext?
            weak var context: JSContext?
            autoreleasepool {
                let harness = makeHarness()
                control = harness.context
                harness.eval("hs.application.frontmost(); void 0")
            }
            autoreleasepool {
                let harness = makeHarness()
                context = harness.context
                harness.eval("var apps = hs.application.installedApps(); void 0")
            }
            #expect(control == nil, "A context that never asked for the list should be released (the test's own premise)")
            #expect(context == nil, "A context that was given the list must be released too")
        }
    }

    // MARK: - Icons

    @Suite("iconForBundleID")
    @MainActor
    struct IconTests {
        init() {
            ApplicationInfoCache.shared.invalidate()
        }

        private var renders: Int { ApplicationInfoCache.shared.iconRenderCount }

        /// The icon drawn the way iconForBundleID() draws it, with no cache
        private func nativeIconPNG(at path: String) -> String? {
            let icon = NSWorkspace.shared.icon(forFile: path)
            let target = NSSize(width: 44, height: 44)
            guard let bitmap = unsafe NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 88, pixelsHigh: 88,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32) else { return nil }
            bitmap.size = target
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            icon.draw(in: NSRect(origin: .zero, size: target))
            NSGraphicsContext.restoreGraphicsState()
            return bitmap.representation(using: .png, properties: [:])?.base64EncodedString()
        }

        @Test("Returns a PNG, 88 pixels square, and null for a bundle identifier nothing has")
        func testPNG() throws {
            let harness = makeHarness()
            let base64 = try #require(harness.evalString("hs.application.iconForBundleID('com.apple.finder')"))
            let data = try #require(Data(base64Encoded: base64))
            #expect(Array(data.prefix(8)) == [137, 80, 78, 71, 13, 10, 26, 10])
            let bitmap = try #require(NSBitmapImageRep(data: data))
            #expect(bitmap.pixelsWide == 88 && bitmap.pixelsHigh == 88)
            #expect(bitmap.size == NSSize(width: 44, height: 44))
            // Finder's icon is not blank
            let centre = try #require(bitmap.colorAt(x: 44, y: 44))
            #expect(centre.alphaComponent > 0.5)

            let before = renders
            harness.expectTrue("hs.application.iconForBundleID('test.installedapps.no-such-app') === null")
            #expect(renders == before, "Nothing is drawn for an app that is not installed")
            #expect(!harness.hasException)
        }

        @Test("An icon is drawn once, for every context, until the cache is emptied")
        func testDrawnOnce() throws {
            let harness = makeHarness()
            let before = renders
            let first = try #require(harness.evalString("hs.application.iconForBundleID('com.apple.finder')"))
            #expect(renders == before + 1)
            for _ in 0..<5 {
                #expect(harness.evalString("hs.application.iconForBundleID('com.apple.finder')") == first)
            }
            let other = makeHarness()
            #expect(other.evalString("hs.application.iconForBundleID('com.apple.finder')") == first)
            #expect(renders == before + 1)

            ApplicationInfoCache.shared.invalidate()
            #expect(harness.evalString("hs.application.iconForBundleID('com.apple.finder')") == first)
            #expect(renders == before + 2)
            #expect(!harness.hasException && !other.hasException)
        }

        @Test("The PNG is what drawing the app's icon directly gives")
        func testMatchesNativeDrawing() throws {
            let harness = makeHarness()
            let ids = try #require(harness.eval("hs.application.installedApps().map((app) => app.bundleID)") as? [String])
            var checked = 0
            for id in ids {
                guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { continue }
                let expected = try #require(nativeIconPNG(at: url.path))
                harness.context.setObject(id, forKeyedSubscript: "bundleID" as NSString)
                let actual = try #require(harness.evalString("hs.application.iconForBundleID(bundleID)"))
                #expect(actual == expected, "The icon of \(id) should match")
                checked += 1
                if checked == 8 { break }
            }
            #expect(checked == 8)
            #expect(!harness.hasException)
        }

        @Test("A change in a watched folder empties the icons too")
        func testFolderChangeEmptiesIcons() async throws {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            try writeApp(in: root)
            let harness = makeHarness()
            setRoots([root], in: harness)
            harness.eval("hs.application.installedApps(roots)")
            let icon = try #require(harness.evalString("hs.application.iconForBundleID('com.apple.finder')"))
            let before = renders
            #expect(harness.evalString("hs.application.iconForBundleID('com.apple.finder')") == icon)
            #expect(renders == before)

            try writeApp(in: root, name: "Added")
            #expect(await harness.waitForAsync(timeout: 5.0) {
                harness.evalString("hs.application.iconForBundleID('com.apple.finder')") == icon && renders > before
            })
            #expect(!harness.hasException)
        }

        // MARK: Icon files that change in place

        /// Makes an icon of one colour: an .icns file, or a compiled asset catalog with AppIcon
        private func iconData(_ color: NSColor, in root: URL, assetCatalog: Bool) throws -> Data {
            let scratch = root.appendingPathComponent(UUID().uuidString)
            let iconset = scratch.appendingPathComponent("Fixture.iconset")
            try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
            var images: [[String: String]] = []
            for side in [16, 32, 128, 256, 512] {
                for scale in [1, 2] {
                    let pixels = side * scale
                    let bitmap = try #require(unsafe NSBitmapImageRep(
                        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                        isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32))
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
                    color.setFill()
                    NSRect(x: 0, y: 0, width: pixels, height: pixels).fill()
                    // A corner that differs between sizes, so that a change in which size is
                    // picked would show
                    NSColor(calibratedWhite: CGFloat(pixels) / 1024, alpha: 1).setFill()
                    NSRect(x: 0, y: 0, width: pixels / 4, height: pixels / 4).fill()
                    NSGraphicsContext.restoreGraphicsState()
                    let filename = "icon_\(side)x\(side)\(scale == 2 ? "@2x" : "").png"
                    let png = try #require(bitmap.representation(using: .png, properties: [:]))
                    try png.write(to: iconset.appendingPathComponent(filename))
                    images.append(["idiom": "mac", "size": "\(side)x\(side)", "scale": "\(scale)x", "filename": filename])
                }
            }
            func run(_ tool: String, _ arguments: [String]) throws {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: tool)
                process.arguments = arguments
                process.standardOutput = FileHandle.nullDevice
                try process.run()
                process.waitUntilExit()
                try #require(process.terminationStatus == 0, "\(tool) failed")
            }
            if assetCatalog {
                let assets = scratch.appendingPathComponent("Fixture.xcassets")
                let appIcon = assets.appendingPathComponent("AppIcon.appiconset")
                let output = scratch.appendingPathComponent("catalog")
                try FileManager.default.createDirectory(at: appIcon, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                for image in images {
                    let filename = try #require(image["filename"])
                    try FileManager.default.copyItem(at: iconset.appendingPathComponent(filename), to: appIcon.appendingPathComponent(filename))
                }
                let metadata: [String: Any] = ["info": ["version": 1, "author": "xcode"], "images": images]
                try JSONSerialization.data(withJSONObject: metadata).write(to: appIcon.appendingPathComponent("Contents.json"))
                try run("/usr/bin/xcrun", ["actool", assets.path, "--compile", output.path,
                                           "--platform", "macosx", "--minimum-deployment-target", "15.6",
                                           "--app-icon", "AppIcon", "--output-partial-info-plist", scratch.appendingPathComponent("partial.plist").path])
                return try Data(contentsOf: output.appendingPathComponent("Assets.car"))
            }
            let output = scratch.appendingPathComponent("Fixture.icns")
            try run("/usr/bin/iconutil", ["-c", "icns", "-o", output.path, iconset.path])
            return try Data(contentsOf: output)
        }

        /// Takes a fixture app out of Launch Services again. There is no public call for that, so
        /// the system's own tool does it; a deleted app is otherwise listed there for good.
        private func unregister(_ app: URL) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath:
                "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister")
            process.arguments = ["-u", app.path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return }
            process.waitUntilExit()
        }

        /// These register a fixture app with Launch Services, which is the only way
        /// iconForBundleID() can find it. The app is in the repository's ignored `artifacts`
        /// folder (Launch Services does not look in the temporary directory); it is unregistered
        /// and deleted after.
        @Test("An icon file that changes in place is drawn again, though the bundle's date did not change",
              arguments: [("CFBundleIconFile", "AppIcon.icns"), ("CFBundleIconName", "AppIcon")])
        func testIconFileChangedInPlace(iconKey: String, iconName: String) async throws {
            let root = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("artifacts/\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let assetCatalog = iconKey == "CFBundleIconName"
            let red = try iconData(.red, in: root, assetCatalog: assetCatalog)
            let blue = try iconData(.blue, in: root, assetCatalog: assetCatalog)
            try #require(red != blue, "The two icons must differ")

            let app = root.appendingPathComponent("IconFixture.app")
            let contents = app.appendingPathComponent("Contents")
            let resources = contents.appendingPathComponent("Resources")
            let executables = contents.appendingPathComponent("MacOS")
            try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: executables, withIntermediateDirectories: true)
            let executable = executables.appendingPathComponent("Fixture")
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
            let bundleID = "test.installedapps.icon.\(UUID().uuidString)"
            let info = try PropertyListSerialization.data(fromPropertyList: [
                "CFBundleIdentifier": bundleID, "CFBundleName": "IconFixture",
                "CFBundleExecutable": "Fixture", "CFBundlePackageType": "APPL",
                "CFBundleVersion": "1", "CFBundleShortVersionString": "1.0",
                iconKey: iconName
            ], format: .xml, options: 0)
            let infoPath = contents.appendingPathComponent("Info.plist")
            try info.write(to: infoPath)
            let infoDate = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
            try FileManager.default.setAttributes([.modificationDate: infoDate], ofItemAtPath: infoPath.path)
            let icon = resources.appendingPathComponent(assetCatalog ? "Assets.car" : "AppIcon.icns")
            try red.write(to: icon)
            let iconDate = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
            try FileManager.default.setAttributes([.modificationDate: iconDate], ofItemAtPath: icon.path)
            func modified(_ url: URL) throws -> Date? {
                try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
            }

            try #require(Bundle(url: app)?.bundleIdentifier == bundleID)
            try #require(LSRegisterURL(app as CFURL, true) == noErr)
            defer { unregister(app) }
            let harness = makeHarness()
            harness.context.setObject(bundleID, forKeyedSubscript: "fixtureBundleID" as NSString)
            try #require(await harness.waitForAsync(timeout: 5.0) {
                NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil
            }, "Launch Services must know the fixture before its icon is asked for")

            let before = try #require(harness.evalString("hs.application.iconForBundleID(fixtureBundleID)"))
            let beforeData = try #require(Data(base64Encoded: before))
            let original = try #require(NSBitmapImageRep(data: beforeData))
            let centre = try #require(original.colorAt(x: 44, y: 44)?.usingColorSpace(.deviceRGB))
            #expect(centre.redComponent > 0.9 && centre.blueComponent < 0.1, "The first icon is red")
            let drawn = renders
            let appDate = try modified(app)
            let rootDate = try modified(root)

            try blue.write(to: icon, options: .atomic)
            // The icon file's dates are kept whole seconds apart for Icon Services, and the
            // dates of the app and of its folder are left as they were
            try FileManager.default.setAttributes([.modificationDate: iconDate.addingTimeInterval(2)], ofItemAtPath: icon.path)
            #expect(try modified(app) == appDate)
            #expect(try modified(root) == rootDate)
            // The cache must draw again. Icon Services may still hand back the old artwork, so
            // the result is compared with drawing directly, not with a colour.
            let expected = try #require(nativeIconPNG(at: app.path))
            #expect(harness.evalString("hs.application.iconForBundleID(fixtureBundleID)") == expected)
            #expect(renders == drawn + 1, "A changed icon file must be drawn again")

            // An Info.plist can change size and keep its date. The icon is drawn again for that too.
            try (info + Data("\n ".utf8)).write(to: infoPath)
            try FileManager.default.setAttributes([.modificationDate: infoDate], ofItemAtPath: infoPath.path)
            #expect(try modified(infoPath) == infoDate)
            #expect(try modified(app) == appDate)
            let afterMetadata = try #require(nativeIconPNG(at: app.path))
            #expect(harness.evalString("hs.application.iconForBundleID(fixtureBundleID)") == afterMetadata)
            #expect(renders == drawn + 2, "A changed Info.plist must be drawn again")

            // And nothing changed means nothing drawn
            #expect(harness.evalString("hs.application.iconForBundleID(fixtureBundleID)") == afterMetadata)
            #expect(renders == drawn + 2)
            #expect(!harness.hasException)
        }
    }

    // MARK: - killPid

    @Suite("killPid")
    @MainActor
    struct KillPidTests {
        private func startSleep() throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["30"]
            try process.run()
            return process
        }

        private func waitForExit(_ process: Process) {
            let deadline = Date().addingTimeInterval(3)
            while process.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
        }

        @Test("Refuses process 0, process 1, a negative process ID and this process")
        func testRefusals() {
            let harness = makeHarness()
            harness.expectTrue("hs.application.killPid(0, false) === false")
            harness.expectTrue("hs.application.killPid(1, false) === false")
            harness.expectTrue("hs.application.killPid(-1, true) === false")
            harness.expectTrue("hs.application.killPid(\(ProcessInfo.processInfo.processIdentifier), false) === false")
            #expect(!harness.hasException)
        }

        @Test("Returns false for a process that does not exist")
        func testNoSuchProcess() {
            let harness = makeHarness()
            // Process IDs on macOS stop below 100000
            harness.expectTrue("hs.application.killPid(999999, false) === false")
            harness.expectTrue("hs.application.killPid(99999999999, true) === false")
            #expect(!harness.hasException)
        }

        @Test("force false sends SIGTERM to a process the test started")
        func testTerminate() throws {
            let process = try startSleep()
            defer { if process.isRunning { process.terminate() } }
            let harness = makeHarness()
            harness.expectTrue("hs.application.killPid(\(process.processIdentifier), false) === true")
            waitForExit(process)
            try #require(!process.isRunning)
            #expect(process.terminationReason == .uncaughtSignal)
            #expect(process.terminationStatus == SIGTERM)
        }

        @Test("force true sends SIGKILL to a process the test started")
        func testKill() throws {
            let process = try startSleep()
            defer { if process.isRunning { process.terminate() } }
            let harness = makeHarness()
            harness.expectTrue("hs.application.killPid(\(process.processIdentifier), true) === true")
            waitForExit(process)
            try #require(!process.isRunning)
            #expect(process.terminationReason == .uncaughtSignal)
            #expect(process.terminationStatus == SIGKILL)
        }
    }
}
