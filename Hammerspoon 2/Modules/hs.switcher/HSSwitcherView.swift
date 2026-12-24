//
//  HSSwitcherView.swift
//  Hammerspoon 2
//
//  Fork-only. Part of hs.switcher.
//

import AppKit
import SwiftUI

/// The picker: a vertical list of applications, each followed by its windows and its browser
/// tabs, with the filter field above it once the user has typed something.
struct HSSwitcherView: View {
    @Bindable var state: HSSwitcherState
    let placeholder: String
    /// Called with the application's index and the row's (-1 for the application's header)
    /// when a row is clicked
    let onPick: (_ appIndex: Int, _ rowIndex: Int) -> Void

    var body: some View {
        let apps = state.filteredApps()
        VStack(alignment: .leading, spacing: 0) {
            if state.mode == .filter || !state.filterText.isEmpty {
                searchHeader
                Divider()
            }
            if apps.isEmpty {
                Text("No matches")
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 16).padding(.vertical, 24)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(apps.enumerated()), id: \.element.pid) { appIndex, app in
                                appHeader(app: app, appIndex: appIndex)
                                    .id("a\(app.pid)")
                                ForEach(Array(app.windows.enumerated()), id: \.element.stableID) { windowIndex, window in
                                    windowRow(window: window, appIndex: appIndex, rowIndex: windowIndex)
                                        .id("w\(window.stableID)")
                                }
                                // The browser's tabs follow its windows, and so do their row indexes
                                ForEach(Array(state.visibleTabs(for: app).enumerated()), id: \.offset) { tabIndex, tab in
                                    tabRow(tab: tab, appIndex: appIndex, rowIndex: app.windows.count + tabIndex)
                                        .id("t\(app.pid)-\(tabIndex)")
                                }
                            }
                        }
                    }
                    .onChange(of: state.selectedAppIndex) { scrollToSelection(proxy) }
                    .onChange(of: state.selectedWindowIndex) { scrollToSelection(proxy) }
                }
            }
        }
        .frame(width: 640, height: 480, alignment: .topLeading)
        .background(.thinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var searchHeader: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundColor(.secondary)
            Text(state.filterText.isEmpty ? placeholder : state.filterText)
                .foregroundColor(state.filterText.isEmpty ? .secondary : .primary)
                .font(.system(size: 15, weight: .medium))
            Spacer()
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    /// An application's header. It is highlighted itself only when the application has no rows
    /// to highlight.
    @ViewBuilder
    private func appHeader(app: HSAppEntry, appIndex: Int) -> some View {
        let isHighlighted = (appIndex == state.selectedAppIndex) && state.rowCount(for: app) == 0
        let tabCount = state.visibleTabs(for: app).count
        HStack(spacing: 10) {
            iconView(app: app)
            Text(app.name)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(isHighlighted ? .white : .primary)
            Text(tabCount > 0 ? "(\(app.windows.count) · \(tabCount) tabs)" : "(\(app.windows.count))")
                .font(.system(size: 11))
                .foregroundColor(isHighlighted ? .white.opacity(0.7) : .secondary)
            Spacer()
        }
        .padding(.horizontal, 14).padding(.vertical, 6)
        .background(isHighlighted ? Color.accentColor : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { onPick(appIndex, -1) }
    }

    @ViewBuilder
    private func windowRow(window: HSWindowEntry, appIndex: Int, rowIndex: Int) -> some View {
        let isSelected = (appIndex == state.selectedAppIndex) && (rowIndex == state.selectedWindowIndex)
        HStack(spacing: 10) {
            Spacer().frame(width: 32)
            Text(window.title.isEmpty ? "(untitled)" : window.title)
                .font(.system(size: 13))
                .foregroundColor(isSelected ? .white : .primary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
        }
        .padding(.horizontal, 14).padding(.vertical, 4)
        .background(isSelected ? Color.accentColor : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { onPick(appIndex, rowIndex) }
    }

    /// A browser tab: indented further than a window and marked with a globe, so it reads as
    /// something inside the browser rather than as one more window.
    @ViewBuilder
    private func tabRow(tab: HSSwitcherTab, appIndex: Int, rowIndex: Int) -> some View {
        let isSelected = (appIndex == state.selectedAppIndex) && (rowIndex == state.selectedWindowIndex)
        HStack(spacing: 8) {
            Spacer().frame(width: 44)
            Image(systemName: "globe")
                .font(.system(size: 10))
                .foregroundColor(isSelected ? .white.opacity(0.85) : .secondary)
            Text(tab.title.isEmpty ? tab.url : tab.title)
                .font(.system(size: 12.5))
                .foregroundColor(isSelected ? .white : .primary.opacity(0.85))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
        }
        .padding(.horizontal, 14).padding(.vertical, 4)
        .background(isSelected ? Color.accentColor : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { onPick(appIndex, rowIndex) }
    }

    /// Keeps the selected row in view as the keys move it through the list.
    private func scrollToSelection(_ proxy: ScrollViewProxy) {
        let apps = state.filteredApps()
        guard state.selectedAppIndex >= 0, state.selectedAppIndex < apps.count else { return }
        let app = apps[state.selectedAppIndex]
        let row = state.selectedWindowIndex
        if row >= 0, row < app.windows.count {
            proxy.scrollTo("w\(app.windows[row].stableID)")
        } else if row >= app.windows.count, row < state.rowCount(for: app) {
            proxy.scrollTo("t\(app.pid)-\(row - app.windows.count)")
        } else {
            proxy.scrollTo("a\(app.pid)")
        }
    }

    @ViewBuilder
    private func iconView(app: HSAppEntry) -> some View {
        if let icon = app.icon {
            Image(nsImage: icon).resizable().frame(width: 22, height: 22)
        } else {
            RoundedRectangle(cornerRadius: 4)
                .fill(Color.secondary.opacity(0.3))
                .frame(width: 22, height: 22)
        }
    }
}
