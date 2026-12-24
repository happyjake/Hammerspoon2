//
//  ForkLaunch.swift
//  Hammerspoon 2
//
//  Fork-only. Work this fork does once, at process start, before anything else runs.
//

import Foundation

@_documentation(visibility: private)
enum ForkLaunch {
    /// Called first in `Hammerspoon_2App.init()`.
    static func prepare() {
        raiseOpenFileLimit()
    }

    /// The soft limit on open file descriptors before and after `raiseOpenFileLimit()`,
    /// for the test that proves the raise happened.
    private(set) static var openFileLimit: (before: rlim_t, after: rlim_t)?

    /// macOS starts a GUI app with a soft `RLIMIT_NOFILE` of 256. A long-running automation host
    /// holds webviews, sockets, SQLite handles, serial ports and task pipes, and at 256 every
    /// `open()` fails with EMFILE (clipboard image capture was the first thing to stop). Raise
    /// the soft limit toward the kernel's per-process ceiling.
    static func raiseOpenFileLimit() {
        var limit = rlimit()
        guard unsafe getrlimit(RLIMIT_NOFILE, &limit) == 0 else {
            AKWarning("ForkLaunch: getrlimit(RLIMIT_NOFILE) failed")
            return
        }
        let before = limit.rlim_cur

        // The kernel rejects a soft limit above kern.maxfilesperproc
        var perProcess: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let known = unsafe sysctlbyname("kern.maxfilesperproc", &perProcess, &size, nil, 0) == 0 && perProcess > 0
        let kernelCap: rlim_t = known ? rlim_t(perProcess) : 10240
        let wanted = min(min(rlim_t(65536), kernelCap), limit.rlim_max)

        guard wanted > before else {
            openFileLimit = (before, before)
            return
        }
        limit.rlim_cur = wanted
        if unsafe setrlimit(RLIMIT_NOFILE, &limit) == 0 {
            openFileLimit = (before, wanted)
            AKDebug("ForkLaunch: raised the open-file limit from \(before) to \(wanted)")
        } else {
            openFileLimit = (before, before)
            AKWarning("ForkLaunch: setrlimit(RLIMIT_NOFILE, \(wanted)) failed")
        }
    }
}
