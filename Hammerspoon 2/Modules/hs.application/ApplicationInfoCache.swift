//
//  ApplicationInfoCache.swift
//  Hammerspoon 2
//
//  Fork-only. What is behind hs.application.installedApps() and iconForBundleID(): the scan of
//  the application folders, the rendered icons, and the caches that make both cheap to call on
//  every keystroke of a launcher. The JavaScript members are in HSApplicationModule+Fork.swift.
//

import AppKit
import Darwin
import Foundation
import JavaScriptCore

/// The result of one scan of the application folders, for one list of extra roots.
final class InstalledAppsScan {
    let apps: [[String: Any]]
    let timestamp: TimeInterval
    /// Unique to this scan, so a JavaScript context can tell whether the array it made is current
    let serial: Int

    init(apps: [[String: Any]], timestamp: TimeInterval, serial: Int) {
        self.apps = apps
        self.timestamp = timestamp
        self.serial = serial
    }
}

/// Scans and rendered icons, shared by every JavaScript context so that they survive a
/// configuration reload. Native data only: a JSValue kept here would keep its context alive.
@MainActor
final class ApplicationInfoCache {
    static let shared = ApplicationInfoCache()

    private var scans: [[String]: InstalledAppsScan] = [:]
    private var icons: [String: IconEntry] = [:]
    private let scanLifetime: TimeInterval = 30
    private let rootWatcher = InstalledAppsRootWatcher()
    private var nextSerial = 0

    /// Goes up each time everything is thrown away
    private(set) var generation = 0
    /// How many icons have been drawn, for tests
    private(set) var iconRenderCount = 0

    private struct IconEntry {
        let path: String
        let files: [IconFile]
        let base64: String
    }

    /// Throws away every scan and icon. The next call scans and draws again.
    func invalidate() {
        scans.removeAll()
        icons.removeAll()
        // Watches are reopened by the next scan: a replaced root may have a new inode, and a
        // root that is no longer asked for must not hold a file descriptor for ever.
        rootWatcher.cancelAll()
        generation += 1
    }

    private func refreshIfNeeded() {
        if rootWatcher.consumeDirty() { invalidate() }
    }

    // MARK: - Installed apps

    /// The apps under the standard application folders and `extraRoots`, scanned at most every
    /// 30 seconds, and again as soon as one of those folders changes.
    func installedApps(extraRoots: [String]) -> InstalledAppsScan {
        refreshIfNeeded()
        // Bound what is kept when callers pass many different lists of roots
        if scans[extraRoots] == nil, scans.count >= 32 { invalidate() }
        let now = Date().timeIntervalSince1970
        if let scan = scans[extraRoots], now - scan.timestamp < scanLifetime {
            return scan
        }
        nextSerial += 1
        let scan = InstalledAppsScan(apps: scanInstalledApps(extraRoots), timestamp: now, serial: nextSerial)
        scans[extraRoots] = scan
        return scan
    }

    private func scanInstalledApps(_ extraRoots: [String]) -> [[String: Any]] {
        let standardRoots = [
            "/Applications",
            NSString(string: "~/Applications").expandingTildeInPath,
            "/System/Applications",
            "/System/Applications/Utilities",
            // Where Safari really is since macOS 13. /Applications/Safari.app is a symlink with
            // the hidden flag, which a scan that skips hidden files never sees.
            "/System/Cryptexes/App/System/Applications",
            // Keychain Access, Archive Utility, Directory Utility and others, since macOS 13
            "/System/Library/CoreServices/Applications",
            // A root may be one app bundle. Finder is listed alone, as its neighbours in
            // CoreServices (Dock, loginwindow and so on) are not apps anyone launches.
            "/System/Library/CoreServices/Finder.app"
        ]

        var seen = Set<String>()
        var result: [[String: Any]] = []
        for root in standardRoots + extraRoots {
            // Watch before scanning, so that a change that races the scan is still noticed
            rootWatcher.watch(root)
            for url in Self.appBundles(in: root) {
                guard let (info, innerBundle) = Self.readAppInfo(at: url),
                      let bundleID = info["CFBundleIdentifier"] as? String else { continue }
                if seen.contains(bundleID) { continue }
                // Only apps with no user interface at all are left out. Menu bar apps
                // (LSUIElement) have no Dock icon, but people launch them.
                if (info["LSBackgroundOnly"] as? Bool == true) || (info["NSBGOnly"] as? Bool == true) { continue }
                seen.insert(bundleID)

                let name = info["CFBundleName"] as? String ?? url.deletingPathExtension().lastPathComponent
                let iconPath = Self.iconPath(info: info, appPath: url.path, innerBundle: innerBundle)
                result.append([
                    "name": name,
                    "displayName": info["CFBundleDisplayName"] as? String ?? name,
                    "bundleID": bundleID,
                    "path": url.path,
                    "iconPath": iconPath ?? NSNull()
                ])
            }
        }
        return result
    }

    /// The app bundles in a folder and in the folders directly inside it, or the root itself
    /// when it is an app bundle.
    private static func appBundles(in root: String) -> [URL] {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: root) else { return [] }
        let rootURL = URL(fileURLWithPath: root)
        if rootURL.pathExtension == "app" { return [rootURL] }

        var found: [URL] = []
        let entries = (try? fileManager.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        for entry in entries {
            if entry.pathExtension == "app" {
                found.append(entry)
                continue
            }
            // One level down, for folders such as /Applications/Utilities
            var isDirectory: ObjCBool = false
            guard unsafe fileManager.fileExists(atPath: entry.path, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
            let inner = (try? fileManager.contentsOfDirectory(at: entry, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            found += inner.filter { $0.pathExtension == "app" }
        }
        return found
    }

    /// Reads an app's Info.plist from either bundle layout:
    ///   - macOS: `Foo.app/Contents/Info.plist`
    ///   - iOS wrapper: `Foo.app/Wrapper/<Inner>.app/Info.plist`, which is how the App Store
    ///     installs iPhone and iPad apps on Apple silicon.
    /// `innerBundle` is the wrapped bundle of a wrapper app, and nil for a macOS bundle.
    private static func readAppInfo(at appURL: URL) -> (info: [String: Any], innerBundle: URL?)? {
        if let info = plistDictionary(at: appURL.appendingPathComponent("Contents/Info.plist")) {
            return (info, nil)
        }
        if let inner = wrappedBundleURL(at: appURL),
           let info = plistDictionary(at: inner.appendingPathComponent("Info.plist")) {
            return (info, inner)
        }
        return nil
    }

    private static func plistDictionary(at url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? unsafe PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }

    /// The bundle inside an iOS wrapper app: where the `WrappedBundle` symlink the App Store
    /// makes points, or else the first `Wrapper/*.app` that has an Info.plist.
    private static func wrappedBundleURL(at appURL: URL) -> URL? {
        let fileManager = FileManager.default
        let linkPath = appURL.appendingPathComponent("WrappedBundle").path
        if let destination = try? fileManager.destinationOfSymbolicLink(atPath: linkPath) {
            let resolved = destination.hasPrefix("/")
                ? URL(fileURLWithPath: destination)
                : appURL.appendingPathComponent(destination).standardizedFileURL
            if fileManager.fileExists(atPath: resolved.appendingPathComponent("Info.plist").path) {
                return resolved
            }
        }
        let wrapper = appURL.appendingPathComponent("Wrapper")
        let entries = (try? fileManager.contentsOfDirectory(at: wrapper, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return entries.first {
            $0.pathExtension == "app" && fileManager.fileExists(atPath: $0.appendingPathComponent("Info.plist").path)
        }
    }

    private static let wrapperIconSuffixes = ["@3x.png", "@2x.png", ".png", "@2x~ipad.png", "~ipad.png"]

    /// The path of the bundle's primary icon file: an `.icns` for a macOS bundle, an app icon
    /// PNG for an iOS wrapper. Nil if the bundle declares no icon file, or the file is missing
    /// (an icon that only exists in an asset catalog has no file of its own).
    private static func iconPath(info: [String: Any], appPath: String, innerBundle: URL?) -> String? {
        var iconName: String?
        // CFBundleIcons > CFBundlePrimaryIcon > CFBundleIconFile, or the last of CFBundleIconFiles
        if let icons = info["CFBundleIcons"] as? [String: Any],
           let primary = icons["CFBundlePrimaryIcon"] as? [String: Any] {
            iconName = primary["CFBundleIconFile"] as? String ?? (primary["CFBundleIconFiles"] as? [String])?.last
        }
        // The older top-level CFBundleIconFile
        guard var name = iconName ?? info["CFBundleIconFile"] as? String else { return nil }

        if let innerBundle {
            // The icons of an iOS bundle are PNGs at its root, named like AppIcon60x60@2x.png.
            // Try the usual scale and idiom suffixes, best first.
            let base = (name as NSString).deletingPathExtension
            return wrapperIconSuffixes
                .map { innerBundle.appendingPathComponent(base + $0).path }
                .first { FileManager.default.fileExists(atPath: $0) }
        }

        if (name as NSString).pathExtension.isEmpty { name += ".icns" }
        let path = (appPath as NSString).appendingPathComponent("Contents/Resources/\(name)")
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    // MARK: - Icons

    /// The app's icon as a base64-encoded PNG, 88 pixels square. Nil if no app has this bundle
    /// identifier. A drawn icon is kept until the app's bundle, Info.plist or icon files change.
    func iconPNGBase64(forBundleID bundleID: String) -> String? {
        refreshIfNeeded()
        let workspace = NSWorkspace.shared
        guard let url = workspace.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        if icons[bundleID] == nil, icons.count >= 256 { invalidate() }
        rootWatcher.watch(url.deletingLastPathComponent().path)
        rootWatcher.watch(url.path)
        if let cached = icons[bundleID], cached.path == url.path, cached.files.allSatisfy(\.isCurrent) {
            return cached.base64
        }
        // Only a miss works out which files the icon depends on. A hit just stats them.
        let files = Self.iconFiles(at: url)
        iconRenderCount += 1
        // The icon has many sizes. Draw it 44 points square at 2x: sharp on a Retina display at
        // the sizes a list row uses, without being large.
        let icon = workspace.icon(forFile: url.path)
        let target = NSSize(width: 44, height: 44)
        let scale: CGFloat = 2
        guard let bitmap = unsafe NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(target.width * scale), pixelsHigh: Int(target.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32
        ) else { return nil }
        bitmap.size = target
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        icon.draw(in: NSRect(origin: .zero, size: target))
        NSGraphicsContext.restoreGraphicsState()
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return nil }
        let base64 = png.base64EncodedString()
        if files.first?.stamp != nil {
            icons[bundleID] = IconEntry(path: url.path, files: files, base64: base64)
        }
        return base64
    }

    /// Every file whose change may change the icon: the bundle, its Info.plist, its resources
    /// folder and asset catalog, and each icon file it names.
    private static func iconFiles(at appURL: URL) -> [IconFile] {
        var paths = [appURL.path, appURL.appendingPathComponent("Contents/Info.plist").path]
        if let (info, innerBundle) = readAppInfo(at: appURL) {
            let resources = innerBundle ?? appURL.appendingPathComponent("Contents/Resources")
            if let innerBundle {
                paths.append(innerBundle.appendingPathComponent("Info.plist").path)
            }
            // The resources folder is tracked even when it is missing, so that an icon supplied
            // later replaces the generic one drawn before.
            paths.append(resources.path)
            paths.append(resources.appendingPathComponent("Assets.car").path)
            let primary = (info["CFBundleIcons"] as? [String: Any])?["CFBundlePrimaryIcon"] as? [String: Any]
            for declaration in [info, primary ?? [:]] {
                var names = declaration["CFBundleIconFiles"] as? [String] ?? []
                if let file = declaration["CFBundleIconFile"] as? String { names.append(file) }
                if let name = declaration["CFBundleIconName"] as? String { names.append(name) }
                for name in names {
                    if innerBundle != nil {
                        // Icon Services may pick any of the sizes, not only the best one
                        paths.append(resources.appendingPathComponent(name).path)
                        let base = (name as NSString).deletingPathExtension
                        paths += wrapperIconSuffixes.map { resources.appendingPathComponent(base + $0).path }
                    } else {
                        let filename = (name as NSString).pathExtension.isEmpty ? name + ".icns" : name
                        paths.append(resources.appendingPathComponent(filename).path)
                    }
                }
            }
        }
        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }.map(IconFile.init)
    }
}

/// What a file looked like at one moment: enough to tell that it has been changed or replaced
private struct FileStamp: Equatable {
    let seconds: Int
    let nanoseconds: Int
    let size: Int64
    let inode: UInt64

    init?(_ path: String) {
        var info = Darwin.stat()
        guard unsafe Darwin.fstatat(AT_FDCWD, path, &info, 0) == 0 else { return nil }
        seconds = info.st_mtimespec.tv_sec
        nanoseconds = info.st_mtimespec.tv_nsec
        size = info.st_size
        inode = info.st_ino
    }
}

/// A file an app's icon depends on, and what it looked like when the icon was drawn
private struct IconFile {
    let path: String
    let stamp: FileStamp?

    init(_ path: String) {
        self.path = path
        stamp = FileStamp(path)
    }

    var isCurrent: Bool { stamp == FileStamp(path) }
}

/// Watches the application folders and sets a flag when one of them changes, so that an app
/// installed or deleted shows up in the next call and not when the 30 seconds are up.
///
/// `nonisolated` on purpose. The project's default isolation is the main actor, which would make
/// this class, and the event handlers made in it, main-actor isolated; they run on a private
/// queue, where a main-actor closure traps. The state is guarded by a lock instead.
private nonisolated final class InstalledAppsRootWatcher: @unchecked Sendable {
    private let lock = NSLock()
    private var watchedRoots = Set<String>()
    private var sources: [DispatchSourceFileSystemObject] = []
    private var dirty = false
    private var generation = 0
    private let queue = DispatchQueue(label: "hs.application.installedApps.rootwatch")

    /// Starts watching a folder, if it exists and is not watched yet. A missing folder is tried
    /// again on the next call, as it may be created later.
    func watch(_ root: String) {
        lock.lock()
        let alreadyWatched = watchedRoots.contains(root)
        let watchGeneration = generation
        lock.unlock()
        if alreadyWatched { return }

        let descriptor = unsafe open(root, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .link, .rename, .delete], queue: queue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            // An event from a watch that cancelAll() has already replaced is out of date
            if self.generation == watchGeneration { self.dirty = true }
            self.lock.unlock()
        }
        source.setCancelHandler { close(descriptor) }
        lock.lock()
        watchedRoots.insert(root)
        sources.append(source)
        lock.unlock()
        source.activate()
    }

    /// Whether any watched folder has changed since the last call.
    func consumeDirty() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let wasDirty = dirty
        dirty = false
        return wasDirty
    }

    func cancelAll() {
        lock.lock()
        let toCancel = sources
        sources = []
        watchedRoots = []
        dirty = false
        generation += 1
        lock.unlock()
        toCancel.forEach { $0.cancel() }
    }
}

/// The JavaScript array made from a scan, kept in the JavaScript context it was made in.
///
/// A scan is the same until something changes, and a launcher asks for it on every keystroke, so
/// each context builds its array once and gets that same array back until the scan is replaced.
/// The array is kept on the context's global object, under a registered symbol, and not in a
/// native object: it then lives exactly as long as its context, and a reload needs to release
/// nothing. It is frozen, with its records, so that one caller cannot change what the next gets.
@MainActor
enum InstalledAppsValues {
    private static let lookupSource = """
        (function (generation, roots, serial) {
            const store = globalThis[Symbol.for('hs.application.installedApps')];
            if (!store || store.generation !== generation) return undefined;
            const hit = store.values.get(roots);
            return hit !== undefined && hit.serial === serial ? hit.apps : undefined;
        })
        """

    private static let storeSource = """
        (function (generation, roots, serial, apps) {
            const symbol = Symbol.for('hs.application.installedApps');
            let store = globalThis[symbol];
            if (!store || store.generation !== generation) {
                store = { generation: generation, values: new Map() };
                Object.defineProperty(globalThis, symbol, { value: store, configurable: true });
            }
            for (let i = 0; i < apps.length; i++) Object.freeze(apps[i]);
            store.values.set(roots, { serial: serial, apps: Object.freeze(apps) });
            return apps;
        })
        """

    /// The frozen array for `scan` in `context`: the one made before, or a new one.
    static func value(for scan: InstalledAppsScan, extraRoots: [String], generation: Int, in context: JSContext) -> JSValue? {
        // The roots as one string, to key the context's map. Two lists could only make the same
        // string from paths that contain a NUL, and they would still not be given each other's
        // array: their scans have different serials.
        let roots = extraRoots.joined(separator: "\0")
        if let hit = context.evaluateScript(lookupSource)?.call(withArguments: [generation, roots, scan.serial]),
           hit.isArray {
            return hit
        }
        return context.evaluateScript(storeSource)?.call(withArguments: [generation, roots, scan.serial, scan.apps])
    }
}
