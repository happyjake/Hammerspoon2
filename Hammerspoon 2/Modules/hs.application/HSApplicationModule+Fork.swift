//
//  HSApplicationModule+Fork.swift
//  Hammerspoon 2
//
//  Fork-only additions to hs.application: the list of installed apps and their icons, for a
//  launcher, and a signal for a process that is not an app. The caches behind the first two are
//  in ApplicationInfoCache.swift.
//

import Darwin
import Foundation
import JavaScriptCore

@objc protocol HSApplicationModuleForkAPI: JSExport {
    /// List the apps installed on this Mac.
    ///
    /// These places are searched, in this order, and an app found twice (by bundle identifier)
    /// is listed where it was found first:
    ///   1. `/Applications`
    ///   2. `~/Applications`
    ///   3. `/System/Applications`
    ///   4. `/System/Applications/Utilities`
    ///   5. `/System/Cryptexes/App/System/Applications` (where Safari really is)
    ///   6. `/System/Library/CoreServices/Applications` (Keychain Access, Archive Utility and others)
    ///   7. `/System/Library/CoreServices/Finder.app`
    ///   8. `extraRoots`
    ///
    /// Each place is a folder, searched with the folders directly inside it, or a single `.app`
    /// bundle. iPhone and iPad apps installed from the App Store are listed with the name and
    /// icon of the app inside their wrapper and the path of the wrapper, which is what you
    /// launch. Menu bar apps are listed; apps with no user interface at all (`LSBackgroundOnly`)
    /// are not.
    ///
    /// The list is cheap to ask for often. A scan is kept for 30 seconds and replaced as soon as
    /// one of the places searched changes (an app is installed or deleted), and it survives a
    /// configuration reload. Until it is replaced, every call with the same `extraRoots` returns
    /// the very same array, which is frozen along with its records: use `apps.slice()` to sort a
    /// copy, or `apps.map(app => ({...app}))` for records you can change.
    ///
    /// - Parameter extraRoots?: {string[] | null} More folders, or single `.app` bundles, to search. A leading `~` is expanded.
    /// - Returns: {ReadonlyArray<Readonly<{name: string, displayName: string, bundleID: string, path: string, iconPath: string | null}>>} One record for each app: its bundle name, the name Finder shows, its bundle identifier, the path of its `.app` bundle, and the path of its icon file (`.icns`, or `.png` for an iPhone or iPad app), or null if it has no icon file of its own
    /// - Example:
    /// ```js
    /// const apps = hs.application.installedApps()
    /// console.log(apps[0].displayName, apps[0].bundleID)
    ///
    /// // Search two more folders as well
    /// const more = hs.application.installedApps(['~/Tools', '~/Dev/Apps'])
    /// ```
    @objc func installedApps(_ extraRoots: JSValue) -> JSValue?

    /// Get an app's icon as PNG data, 88 pixels square, to show in a web page or an image.
    ///
    /// The icon is drawn once and kept, across configuration reloads, until the app's bundle,
    /// its Info.plist or its icon files change.
    /// - Parameter bundleID: The app's bundle identifier (e.g. "com.apple.Safari")
    /// - Returns: {string | null} The PNG data, base64-encoded, or null if no app with that bundle identifier is installed
    /// - Example:
    /// ```js
    /// const b64 = hs.application.iconForBundleID("com.apple.Safari")
    /// const url = "data:image/png;base64," + b64
    /// ```
    @objc func iconForBundleID(_ bundleID: String) -> String?

    /// Send a termination signal to any process, by process ID. For an app, prefer
    /// `HSApplication.kill()`, which asks it to quit.
    /// - Parameter pid: The process ID. Process 0, process 1 and Hammerspoon 2 itself are refused.
    /// - Parameter force: True to send SIGKILL, which the process cannot catch; false to send SIGTERM
    /// - Returns: True if the signal was sent, false if it was refused or failed (no such process, or not permitted)
    /// - Example:
    /// ```js
    /// hs.application.killPid(12345, false)   // ask it to terminate
    /// hs.application.killPid(12345, true)    // kill it
    /// ```
    @objc func killPid(_ pid: Int, _ force: Bool) -> Bool
}

extension HSApplicationModule: HSApplicationModuleForkAPI {
    @objc func installedApps(_ extraRoots: JSValue) -> JSValue? {
        guard let context = extraRoots.context else { return nil }
        // Anything that is not an array means "no extra roots", and an element that is not a
        // string is read as one.
        var roots: [String] = []
        if extraRoots.isArray {
            let count = Int(extraRoots.forProperty("length")?.toInt32() ?? 0)
            for index in 0..<max(count, 0) {
                if let root = extraRoots.atIndex(index)?.toString(), !root.isEmpty {
                    roots.append(NSString(string: root).expandingTildeInPath)
                }
            }
        }
        let cache = ApplicationInfoCache.shared
        let scan = cache.installedApps(extraRoots: roots)
        return InstalledAppsValues.value(for: scan, extraRoots: roots, generation: cache.generation, in: context)
    }

    @objc func iconForBundleID(_ bundleID: String) -> String? {
        ApplicationInfoCache.shared.iconPNGBase64(forBundleID: bundleID)
    }

    @objc func killPid(_ pid: Int, _ force: Bool) -> Bool {
        guard pid > 1, pid != Int(ProcessInfo.processInfo.processIdentifier), let target = pid_t(exactly: pid) else {
            AKWarning("hs.application.killPid: refused to signal pid \(pid)")
            return false
        }
        let signal = force ? SIGKILL : SIGTERM
        guard kill(target, signal) == 0 else {
            let reason = unsafe String(cString: strerror(errno))
            AKError("hs.application.killPid: kill(\(pid), \(signal)) failed: \(reason)")
            return false
        }
        return true
    }
}
