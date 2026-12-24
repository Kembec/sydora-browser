import Foundation
import SydoraRustCore

/// Sydora: the Rust core's history (sydora/core/src/history.rs) as Swift
/// sees it. Nothing here waits for the disk, except `flush` and the first
/// question while the pages are still being read.
final class HistoryIndex: Sendable {
    /// Any thread may use it; it lives as long as this object.
    nonisolated(unsafe) private let handle: OpaquePointer?

    init(file: URL) {
        handle = file.path.withCore { sydora_history_open($0) }
        if handle == nil { log("could not start the history index") }
    }

    deinit {
        let lost = sydora_history_lost_writes(handle)
        if lost > 0 { log("history index: \(lost) visits could not be written") }
        // Writes what is left, then ends the core's thread.
        sydora_history_close(handle)
    }

    func record(url: String, title: String, profile: String, at date: Date) {
        profile.withCore { profile in
            url.withCore { url in
                title.withCore { sydora_history_record(handle, profile, url, $0, date.timeIntervalSince1970) }
            }
        }
    }

    func setTitle(url: String, title: String, profile: String) {
        profile.withCore { profile in
            url.withCore { url in
                title.withCore { sydora_history_set_title(handle, profile, url, $0) }
            }
        }
    }

    func search(_ query: String, in scope: History.Scope, limit: Int) -> [History.Entry] {
        entries(scope.name.withCore { profile in
            query.withCore { sydora_history_search(handle, $0, profile, scope == .allProfiles, max(0, limit)) }
        })
    }

    func recent(in scope: History.Scope, limit: Int) -> [History.Entry] {
        entries(scope.name.withCore { sydora_history_recent(handle, $0, scope == .allProfiles, max(0, limit)) })
    }

    func complete(_ typed: String, profile: String) -> (text: String, url: String)? {
        entries(profile.withCore { profile in
            typed.withCore { sydora_history_complete(handle, $0, profile) }
        }).first.map { ($0.title, $0.url) }
    }

    func entry(for url: String, profile: String) -> History.Entry? {
        entries(profile.withCore { profile in
            url.withCore { sydora_history_entry(handle, $0, profile) }
        }).first
    }

    func flush() {
        sydora_history_flush(handle)
    }

    func reload() {
        sydora_history_reload(handle)
    }

    /// Copies the pages and gives them back to the core.
    private func entries(_ pages: SydoraPages) -> [History.Entry] {
        defer { sydora_pages_free(pages) }
        return UnsafeBufferPointer(start: pages.pages, count: pages.count).map { page in
            History.Entry(url: page.url.string, title: page.title.string, visitCount: Int(page.visits),
                          lastVisit: Date(timeIntervalSince1970: page.last_visit), profile: page.profile.string)
        }
    }
}

private extension History.Scope {
    var name: String {
        if case .profile(let id) = self { id } else { "" }
    }
}
