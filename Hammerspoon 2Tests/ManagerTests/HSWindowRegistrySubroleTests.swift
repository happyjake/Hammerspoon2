//
//  HSWindowRegistrySubroleTests.swift
//  Hammerspoon 2Tests
//
//  Fork-only. The switcher's window registry decides by subrole which windows it tracks, and
//  that decision has to fail open on a subrole that couldn't be read (nil): subrole reads time
//  out while the registry seeds, and when nil was rejected every real window was dropped and
//  the switcher listed no windows for any application. A real window reports
//  `.standardWindow` when it can be read and nil when it can't; only what positively says it
//  isn't a window (this app's own `.unknown` overlay panels) is dropped.
//
//  This is the classification only. Nothing here starts the registry.
//

import Testing
import AXSwift
@testable import Hammerspoon_2

@Suite("HSWindowRegistry subrole switchability")
struct HSWindowRegistrySubroleTests {
    @Test("standard windows are switchable")
    func testStandardIsSwitchable() {
        #expect(HSWindowRegistry.isSwitchableSubrole(.standardWindow) == true)
    }

    @Test("unreadable (nil) subrole fails open — switchable")
    func testNilIsSwitchable() {
        #expect(HSWindowRegistry.isSwitchableSubrole(nil) == true)
    }

    @Test("dialog/floating windows are not dropped by the subrole gate")
    func testDialogIsSwitchable() {
        #expect(HSWindowRegistry.isSwitchableSubrole(.dialog) == true)
        #expect(HSWindowRegistry.isSwitchableSubrole(.floatingWindow) == true)
        #expect(HSWindowRegistry.isSwitchableSubrole(.systemDialog) == true)
    }

    @Test("a subrole AXSwift has no name for is not dropped either")
    func testUnnamedSubroleIsSwitchable() {
        #expect(HSWindowRegistry.isSwitchableSubrole(UIElement.Role.Subrole(rawValue: "AXSomethingNew")) == true)
    }

    @Test("explicit AXUnknown (the app's own overlay panels) is dropped")
    func testUnknownIsNotSwitchable() {
        #expect(HSWindowRegistry.isSwitchableSubrole(.unknown) == false)
        #expect(HSWindowRegistry.isSwitchableSubrole(UIElement.Role.Subrole(rawValue: "AXUnknown")) == false)
    }
}
