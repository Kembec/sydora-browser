import Foundation
import SydoraSecurity

/// Sydora: the agent gateway's local audit log, `agent-audit.jsonl` in the
/// data folder: one line per tool call with the decision (AgentAuditRecord
/// keeps no typed text, page content, full address or token). Readable only
/// by this user (0600); at 1 MB it moves to `agent-audit.1.jsonl`, so it
/// never grows past 2 MB. Written off the main thread; never sent anywhere.
final class AgentAudit: @unchecked Sendable {
    static let shared = AgentAudit()
    static let limit = 1 << 20

    private let queue = DispatchQueue(label: "sydora.agent-audit", qos: .utility)
    private let file: URL

    init(folder: URL = AppPaths.support) {
        file = folder.appendingPathComponent("agent-audit.jsonl")
    }

    func record(_ record: AgentAuditRecord) {
        let line = Data((record.line() + "\n").utf8)
        let file = self.file
        queue.async {
            let files = FileManager.default
            if let size = (try? files.attributesOfItem(atPath: file.path))?[.size] as? Int, size > Self.limit {
                let old = file.deletingPathExtension().appendingPathExtension("1.jsonl")
                try? files.removeItem(at: old)
                try? files.moveItem(at: file, to: old)
            }
            if !files.fileExists(atPath: file.path) {
                files.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            guard let handle = try? FileHandle(forWritingTo: file) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        }
    }

    /// Waits for pending lines (self-test).
    func flush() { queue.sync {} }

    var path: URL { file }
}
