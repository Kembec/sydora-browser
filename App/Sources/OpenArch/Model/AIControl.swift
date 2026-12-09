import Foundation
import SydoraSecurity

/// AI control: OpenArch opens Chrome's DevTools protocol on localhost so an
/// agent (Claude Code with chrome-devtools-mcp, Playwright, Puppeteer) can
/// drive the real browser. Off by default: any program on this Mac could
/// then control the browser, including logged-in tabs.
///
/// Sydora: switching it on makes a sealed grant that expires
/// (SydoraSecurity.AIControlSeal, sealed with a key only this app can read
/// from the keychain), not a plain preference: another program can't switch
/// it on with `defaults write` or `-aiControlEnabled YES`, and it turns
/// itself off after `AIControlSeal.defaultLifetime`. The grant is checked
/// at launch (LaunchPolicy.remoteDebuggingPort); a running browser keeps its
/// port until it quits.
enum AIControl {
    private static let grantKey = "aiControlGrant"
    private static let legacyEnabledKey = "aiControlEnabled"
    private static let portKey = "aiControlPort"

    /// The exact chrome-devtools-mcp release Sydora tells agents to run:
    /// never `@latest`, which would run whatever was published last, with
    /// the browser's sessions in reach. Picked at least 14 days after its
    /// release (sydora/security/STANDARD.md, "Dependencies"); move it with a
    /// review of the release notes.
    static let devToolsMCP = "chrome-devtools-mcp@1.14.0"

    /// Only the persisted value: an argument (`-aiControlGrant …`) is not a
    /// grant.
    private static var storedGrant: Data? {
        guard let bundle = Bundle.main.bundleIdentifier else { return nil }
        return UserDefaults.standard.persistentDomain(forName: bundle)?[grantKey] as? Data
    }

    /// The current grant, if it is authentic and has not expired.
    static var grant: AIControlSeal.Grant? {
        guard let data = storedGrant, case .success(let grant) = AIControlSeal.open(data, secret: SafeStorage.password) else {
            return nil
        }
        return grant
    }

    static var isEnabled: Bool {
        get { grant != nil }
        set {
            UserDefaults.standard.removeObject(forKey: legacyEnabledKey)
            if newValue, let data = try? AIControlSeal.seal(port: configuredPort, secret: SafeStorage.password) {
                UserDefaults.standard.set(data, forKey: grantKey)
            } else {
                UserDefaults.standard.removeObject(forKey: grantKey)
            }
        }
    }

    static var expiresAt: Date? { grant?.expiresAt }

    static var configuredPort: Int {
        get {
            let port = UserDefaults.standard.integer(forKey: portKey)
            return (1024...65535).contains(port) ? port : 9222
        }
        set {
            UserDefaults.standard.set(newValue, forKey: portKey)
            // A grant names its port: a new port needs a new grant.
            if isEnabled { isEnabled = true }
        }
    }

    /// The port to open at launch, 0 when AI control is off. A plain
    /// `aiControlEnabled` left by an older build is no grant: it is removed.
    static var port: Int {
        UserDefaults.standard.removeObject(forKey: legacyEnabledKey)
        return grant?.port ?? 0
    }

    /// For Claude Code: adds Google's DevTools MCP server, pointed at
    /// OpenArch.
    static func claudeCommand(port: Int) -> String {
        "claude mcp add openarch -- npx -y \(devToolsMCP) --browser-url=http://127.0.0.1:\(port)"
    }

    /// The same server for one run of claude (`--mcp-config`): agent chats
    /// in the sidebar get it while AI control is on.
    static func mcpConfig(port: Int) -> String {
        #"{"mcpServers":{"openarch":{"command":"npx","args":["-y","\#(devToolsMCP)","--browser-url=http://127.0.0.1:\#(port)"]}}}"#
    }
}
