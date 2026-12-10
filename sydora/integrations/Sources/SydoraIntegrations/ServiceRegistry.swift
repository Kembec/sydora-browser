import Foundation

/// What Sydora knows about the developer services it is tuned for, declared
/// once: their hosts and the addresses that carry what the user typed.
///
/// Deliberately small (sydora/docs/DEVELOPER-WORKLOAD.md): plain data, no observers,
/// no network, no per-service code. A service listed here costs nothing
/// until an address is checked against it. Add a field only when code
/// reads it; facts that are not verified for a provider stay out (no
/// invented prompt parameters, no guessed account switches).
public struct ServiceDescriptor: Sendable, Equatable {
    public enum Kind: String, Sendable, CaseIterable {
        case issueTracker, aiChat, cloudConsole
    }

    public let id: String
    public let name: String
    public let kind: Kind
    /// Hosts of the service; an entry matches itself and every host below
    /// it ("claude.ai" also "www.claude.ai", not "notclaude.ai").
    public let hosts: [String]
    /// Addresses that put what the user typed into the URL (a new chat with
    /// a question). The typed text is not kept by Sydora (persistableURL).
    public let promptEntries: [PromptEntry]

    public init(id: String, name: String, kind: Kind, hosts: [String], promptEntries: [PromptEntry] = []) {
        self.id = id
        self.name = name
        self.kind = kind
        self.hosts = hosts
        self.promptEntries = promptEntries
    }
}

/// An address that carries a prompt: `host` (and hosts below it), a path
/// equal to `path` (or below it when it ends in "/"), and the query items
/// named in `parameters`.
public struct PromptEntry: Sendable, Equatable {
    public let host: String
    public let path: String
    public let parameters: [String]

    public init(host: String, path: String, parameters: [String]) {
        self.host = host
        self.path = path
        self.parameters = parameters
    }

    func matches(host other: String, path otherPath: String) -> Bool {
        guard ServiceRegistry.hostMatches(other, host) else { return false }
        let normalized = otherPath.isEmpty ? "/" : otherPath
        if path.hasSuffix("/"), path != "/" { return normalized.hasPrefix(path) }
        return normalized == path
    }
}

public enum ServiceRegistry {
    /// The services of the developer workload (RF-012's matrix). Prompt
    /// entries only where the provider's own address takes a question
    /// (claude.ai/new?q=, chatgpt.com/?q=, perplexity.ai/search?q=).
    public static let all: [ServiceDescriptor] = [
        ServiceDescriptor(id: "linear", name: "Linear", kind: .issueTracker, hosts: ["linear.app"]),
        ServiceDescriptor(id: "chatgpt", name: "ChatGPT", kind: .aiChat, hosts: ["chatgpt.com", "chat.openai.com"],
                          promptEntries: [PromptEntry(host: "chatgpt.com", path: "/", parameters: ["q", "prompt"])]),
        ServiceDescriptor(id: "claude", name: "Claude", kind: .aiChat, hosts: ["claude.ai"],
                          promptEntries: [PromptEntry(host: "claude.ai", path: "/new", parameters: ["q"])]),
        ServiceDescriptor(id: "gemini", name: "Gemini", kind: .aiChat, hosts: ["gemini.google.com"]),
        ServiceDescriptor(id: "perplexity", name: "Perplexity", kind: .aiChat, hosts: ["perplexity.ai"],
                          promptEntries: [PromptEntry(host: "perplexity.ai", path: "/search", parameters: ["q"])]),
        ServiceDescriptor(id: "cloudflare", name: "Cloudflare", kind: .cloudConsole,
                          hosts: ["dash.cloudflare.com", "one.dash.cloudflare.com"]),
        ServiceDescriptor(id: "gcp", name: "Google Cloud", kind: .cloudConsole,
                          hosts: ["console.cloud.google.com", "shell.cloud.google.com"]),
        ServiceDescriptor(id: "aws", name: "AWS", kind: .cloudConsole,
                          hosts: ["console.aws.amazon.com", "signin.aws.amazon.com", "awsapps.com"]),
        ServiceDescriptor(id: "azure", name: "Azure", kind: .cloudConsole,
                          hosts: ["portal.azure.com", "shell.azure.com", "login.microsoftonline.com"]),
    ]

    /// The service an address belongs to, or nil.
    public static func service(for url: String) -> ServiceDescriptor? {
        guard let host = URLComponents(string: url)?.host?.lowercased() else { return nil }
        return all.first { $0.hosts.contains { hostMatches(host, $0) } }
    }

    /// Whether |url| carries a prompt in a known prompt entry.
    public static func carriesPrompt(_ url: String) -> Bool {
        persistableURL(url) != url
    }

    /// |url| as Sydora may keep it (history index, saved tabs, archive):
    /// a prompt entry loses its prompt parameters, everything else is
    /// returned unchanged. "https://claude.ai/new?q=secret" becomes
    /// "https://claude.ai/new".
    public static func persistableURL(_ url: String) -> String {
        guard url.contains("?"), var components = URLComponents(string: url),
              let host = components.host?.lowercased(), let items = components.queryItems, !items.isEmpty else { return url }
        let path = components.path
        let names = Set(all.lazy.flatMap(\.promptEntries).filter { $0.matches(host: host, path: path) }.flatMap(\.parameters))
        guard !names.isEmpty, items.contains(where: { names.contains($0.name) }) else { return url }
        let kept = items.filter { !names.contains($0.name) }
        components.queryItems = kept.isEmpty ? nil : kept
        return components.string ?? url
    }

    static func hostMatches(_ host: String, _ entry: String) -> Bool {
        let host = host.lowercased(), entry = entry.lowercased()
        return host == entry || host.hasSuffix("." + entry)
    }
}
