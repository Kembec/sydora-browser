import Foundation
import Observation

/// Sydora: what one sidebar row shows about the window's selection, as its
/// own observable object. A row reads only its own state, so switching tabs
/// re-renders the two rows that changed, not every row of the space
/// (before, each row read `BrowserState.activeItem` and `selection`, and a
/// switch re-evaluated all of them: O(rows) per switch).
@MainActor @Observable
final class SidebarRowState {
    fileprivate(set) var isActive = false
    fileprivate(set) var isSelected = false
}

/// The rows' states of one window, kept in step with `BrowserState`.
@MainActor
final class SidebarRowStates {
    private struct Entry {
        weak var item: Item?
        let state: SidebarRowState
    }

    private var entries: [UUID: Entry] = [:]
    private var activeID: UUID?
    private var selected: Set<UUID> = []
    /// Entries of items that are gone are dropped when the table doubles.
    private var pruneAt = 512

    func state(for item: Item) -> SidebarRowState {
        if let entry = entries[item.id], entry.item === item { return entry.state }
        let state = SidebarRowState()
        state.isActive = item.id == activeID
        state.isSelected = selected.contains(item.id)
        entries[item.id] = Entry(item: item, state: state)
        if entries.count >= pruneAt { prune() }
        return state
    }

    func setActive(_ id: UUID?) {
        guard id != activeID else { return }
        if let old = activeID { entries[old]?.state.isActive = false }
        activeID = id
        if let id { entries[id]?.state.isActive = true }
    }

    func setSelection(_ ids: [UUID]) {
        let now = Set(ids)
        guard now != selected else { return }
        for id in selected.subtracting(now) { entries[id]?.state.isSelected = false }
        for id in now.subtracting(selected) { entries[id]?.state.isSelected = true }
        selected = now
    }

    /// Rows marked active (one at most), for the self-test.
    var activeIDs: [UUID] {
        entries.filter { $0.value.state.isActive }.map(\.key)
    }

    /// A row on screen holds its item, so an entry whose item is gone has no
    /// row left to update.
    private func prune() {
        entries = entries.filter { $0.value.item != nil }
        pruneAt = max(512, entries.count * 2)
    }
}
