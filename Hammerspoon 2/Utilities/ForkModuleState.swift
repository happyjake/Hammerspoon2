//
//  ForkModuleState.swift
//  Hammerspoon 2
//
//  Fork-only. Where a member this fork adds to an upstream module keeps its state.
//
//  The fork adds to an upstream module with an extension (see HSPowerModule+Fork.swift), and an
//  extension cannot have stored properties. It can have a static one, so the extension declares
//  one of these, and asks it for the state of the module instance at hand:
//
//      extension HSFooModule: HSFooModuleForkAPI {
//          private static let forkStates = ForkModuleStates<HSFooModule, FooForkState>()
//          private var forkState: FooForkState { Self.forkStates.state(of: self) { FooForkState() } }
//      }
//
//  State that has to be stopped at reload (a session, a listener, objects it pinned) needs one
//  line in the upstream module's shutdown(), marked `// Fork:`, that calls into the extension.
//

import Foundation

/// The state of one fork addition, for each live instance of the upstream module it extends.
///
/// A module is held weakly, and its state is dropped once it has been deallocated. Until then the
/// state outlives the module's `shutdown()`, so it can refuse a call made after it.
@MainActor
final class ForkModuleStates<Module: AnyObject, State> {
    private struct Entry {
        weak var module: Module?
        let state: State
    }

    private var entries: [ObjectIdentifier: Entry] = [:]

    /// The state of `module`, made by `make` the first time it's asked for
    func state(of module: Module, make: () -> State) -> State {
        // An identifier can be reused by a later module, so the entry is matched on the object too
        if let entry = entries[ObjectIdentifier(module)], entry.module === module {
            return entry.state
        }
        entries = entries.filter { $0.value.module != nil }
        let state = make()
        entries[ObjectIdentifier(module)] = Entry(module: module, state: state)
        return state
    }
}
