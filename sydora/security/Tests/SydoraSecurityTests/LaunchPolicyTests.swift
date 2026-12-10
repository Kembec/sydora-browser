import Foundation
import XCTest
@testable import SydoraSecurity

final class LaunchPolicyTests: XCTestCase {
    let everyday = "/Users/someone/Library/Application Support/Sydora"

    func facts(selfTest: Bool = false, custom: String? = nil) -> LaunchPolicy.Facts {
        .init(isSelfTest: selfTest, customDataDirectory: custom, defaultDataDirectory: everyday)
    }

    func testKind() {
        XCTAssertEqual(LaunchPolicy.kind(facts()), .production)
        XCTAssertEqual(LaunchPolicy.kind(facts(custom: "")), .production)
        XCTAssertEqual(LaunchPolicy.kind(facts(custom: "/tmp/sydora-dev")), .development)
        XCTAssertEqual(LaunchPolicy.kind(facts(selfTest: true)), .selfTest)
        XCTAssertEqual(LaunchPolicy.kind(facts(selfTest: true, custom: everyday)), .selfTest)
    }

    /// SYDORA_DATA_DIR spelled differently but naming the everyday folder
    /// must not turn the everyday data into "development" data.
    func testCustomDirectoryThatIsTheEverydayFolderIsProduction() {
        XCTAssertEqual(LaunchPolicy.kind(facts(custom: everyday + "/")), .production)
        XCTAssertEqual(LaunchPolicy.kind(facts(custom: everyday + "/./")), .production)
        XCTAssertEqual(LaunchPolicy.kind(facts(custom: "/Users/someone/Library/Application Support/x/../Sydora")), .production)
    }

    func testSymlinkToEverydayFolderIsProduction() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("sydora-lp-\(UUID().uuidString)")
        let real = base.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let link = base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let facts = LaunchPolicy.Facts(isSelfTest: false, customDataDirectory: link.path, defaultDataDirectory: real.path)
        XCTAssertEqual(LaunchPolicy.kind(facts), .production)
    }

    func testEachKindHasItsOwnKeychainItem() {
        let names = Set([LaunchKind.production, .development, .selfTest].map {
            LaunchPolicy.safeStorageService(brand: "Sydora", kind: $0)
        })
        XCTAssertEqual(names.count, 3)
        XCTAssertEqual(LaunchPolicy.safeStorageService(brand: "Sydora", kind: .production), "Sydora Safe Storage")
    }

    func testProductionAlwaysRequiresTheLoginKeychain() {
        for team in [true, false] {
            for marker in [true, false] {
                for args in [[], ["--mock-keychain"], ["--login-keychain"]] {
                    XCTAssertEqual(LaunchPolicy.keychain(kind: .production, teamSigned: team, dataUsesLoginKey: marker, arguments: args),
                                   .loginRequired, "team \(team) marker \(marker) args \(args)")
                }
            }
        }
        XCTAssertEqual(LaunchPolicy.onKeyFailure(.loginRequired), .stopAndGuide)
    }

    func testDevelopmentKeepsTheMockKeychainForTestData() {
        XCTAssertEqual(LaunchPolicy.keychain(kind: .development, teamSigned: false, dataUsesLoginKey: false, arguments: []), .mock)
        XCTAssertEqual(LaunchPolicy.keychain(kind: .development, teamSigned: true, dataUsesLoginKey: false, arguments: []), .loginPreferred)
        XCTAssertEqual(LaunchPolicy.keychain(kind: .development, teamSigned: true, dataUsesLoginKey: false, arguments: ["--mock-keychain"]), .mock)
        // Data already on a login key never goes back to the mock key.
        XCTAssertEqual(LaunchPolicy.keychain(kind: .development, teamSigned: false, dataUsesLoginKey: true, arguments: ["--mock-keychain"]),
                       .loginRequired)
        XCTAssertEqual(LaunchPolicy.keychain(kind: .selfTest, teamSigned: false, dataUsesLoginKey: false, arguments: ["--login-keychain"]),
                       .loginPreferred)
        XCTAssertEqual(LaunchPolicy.onKeyFailure(.loginPreferred), .continueOnMock)
    }

    /// A copy of the everyday profile in a development folder carries the
    /// production marker: the development launch must not open it.
    func testMarkerOfAnotherItemIsRefused() {
        let production = LaunchPolicy.safeStorageService(brand: "Sydora", kind: .production)
        let development = LaunchPolicy.safeStorageService(brand: "Sydora", kind: .development)
        XCTAssertFalse(LaunchPolicy.markerMatches(markerService: production, service: development))
        XCTAssertTrue(LaunchPolicy.markerMatches(markerService: development, service: development))
        XCTAssertTrue(LaunchPolicy.markerMatches(markerService: nil, service: development))
    }

    /// A rename of the app renames its marker: the folder's data is on the
    /// keychain key already, and moving it again from the mock key would
    /// garble the values that happen to decrypt with it.
    func testMarkerSavedUnderAnEarlierNameIsAdopted() {
        let service = LaunchPolicy.safeStorageService(brand: "Sydora", kind: .production)
        let items = ["Old Keychain.json": service, "Other Keychain.json": "Other Safe Storage", "Bare Keychain.json": ""]
        let item: (String) -> String? = { items[$0] }
        let names = ["Default", "Other Keychain.json", "Old Keychain.json", "Local State"]
        XCTAssertEqual(LaunchPolicy.earlierMarker(names: names, current: "Sydora Keychain.json", service: service, item: item),
                       "Old Keychain.json")
        // The current marker is there: nothing to adopt.
        XCTAssertNil(LaunchPolicy.earlierMarker(names: names + ["Sydora Keychain.json"], current: "Sydora Keychain.json",
                                                service: service, item: item))
        // Another item's marker, or one that names no item, is never adopted.
        XCTAssertNil(LaunchPolicy.earlierMarker(names: ["Other Keychain.json", "Bare Keychain.json"], current: "Sydora Keychain.json",
                                                service: service, item: item))
        XCTAssertNil(LaunchPolicy.earlierMarker(names: ["Keychain.json.bak"], current: "Sydora Keychain.json",
                                                service: service, item: { _ in service }))
    }

    func testProductionDropsEveryCallerArgument() {
        let argv = ["/Applications/Sydora.app/Contents/MacOS/Sydora", "--remote-debugging-port=9333",
                    "--remote-allow-origins=*", "--load-extension=/tmp/evil", "-aiControlEnabled", "YES", "https://example.com"]
        let (kept, dropped) = LaunchPolicy.engineArguments(argv, kind: .production)
        XCTAssertEqual(kept, [argv[0]])
        XCTAssertEqual(dropped.count, argv.count - 1)
        XCTAssertEqual(LaunchPolicy.engineArguments(argv, kind: .development).kept, argv)
        XCTAssertEqual(LaunchPolicy.engineArguments([], kind: .production).kept, [])
    }

    func testDebuggingPort() {
        let args = ["x", "--remote-debugging-port", "9333"]
        XCTAssertEqual(LaunchPolicy.remoteDebuggingPort(kind: .production, arguments: args, grantedPort: nil), 0)
        XCTAssertEqual(LaunchPolicy.remoteDebuggingPort(kind: .production, arguments: ["x", "--remote-debugging-port=9333"], grantedPort: nil), 0)
        XCTAssertEqual(LaunchPolicy.remoteDebuggingPort(kind: .production, arguments: args, grantedPort: 9222), 9222)
        XCTAssertEqual(LaunchPolicy.remoteDebuggingPort(kind: .production, arguments: [], grantedPort: 80), 0)
        XCTAssertEqual(LaunchPolicy.remoteDebuggingPort(kind: .development, arguments: args, grantedPort: nil), 9333)
        XCTAssertEqual(LaunchPolicy.remoteDebuggingPort(kind: .selfTest, arguments: ["x", "--remote-debugging-port=9444"], grantedPort: nil), 9444)
        XCTAssertEqual(LaunchPolicy.remoteDebuggingPort(kind: .development, arguments: ["x", "--remote-debugging-port", "nope"], grantedPort: nil), 0)
    }
}

final class AIControlSealTests: XCTestCase {
    let secret = Data("0123456789abcdef0123456789abcdef".utf8)
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testRoundTrip() throws {
        let data = try AIControlSeal.seal(port: 9222, now: now, secret: secret)
        guard case .success(let grant) = AIControlSeal.open(data, now: now.addingTimeInterval(60), secret: secret) else {
            return XCTFail("valid grant refused")
        }
        XCTAssertEqual(grant.port, 9222)
        XCTAssertEqual(grant.expiresAt.timeIntervalSince(grant.issuedAt), AIControlSeal.defaultLifetime)
    }

    func testExpires() throws {
        let data = try AIControlSeal.seal(port: 9222, now: now, secret: secret)
        XCTAssertEqual(AIControlSeal.open(data, now: now.addingTimeInterval(AIControlSeal.defaultLifetime + 1), secret: secret),
                       .failure(.expired))
    }

    func testLifetimeIsCapped() throws {
        let data = try AIControlSeal.seal(port: 9222, now: now, lifetime: 30 * 24 * 3600, secret: secret)
        XCTAssertEqual(AIControlSeal.open(data, now: now.addingTimeInterval(AIControlSeal.maximumLifetime + 1), secret: secret),
                       .failure(.expired))
    }

    /// Another process can write preferences but can't seal: a grant made
    /// with another key, an edited port or a pushed-out expiry is refused.
    func testForgeriesAreRefused() throws {
        let data = try AIControlSeal.seal(port: 9222, now: now, secret: secret)
        XCTAssertEqual(AIControlSeal.open(data, now: now, secret: Data("another secret of 24 bytes".utf8)), .failure(.badSeal))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var grant = try XCTUnwrap(object["grant"] as? [String: Any])
        grant["port"] = 9333
        object["grant"] = grant
        XCTAssertEqual(AIControlSeal.open(try JSONSerialization.data(withJSONObject: object), now: now, secret: secret), .failure(.badSeal))
        grant["port"] = 9222
        grant["expiresAt"] = now.timeIntervalSince1970 + 10 * 365 * 24 * 3600
        object["grant"] = grant
        XCTAssertEqual(AIControlSeal.open(try JSONSerialization.data(withJSONObject: object), now: now, secret: secret), .failure(.badSeal))
        XCTAssertEqual(AIControlSeal.open(Data("YES".utf8), now: now, secret: secret), .failure(.malformed))
        XCTAssertEqual(AIControlSeal.open(Data(), now: now, secret: secret), .failure(.malformed))
        XCTAssertEqual(AIControlSeal.open(data, now: now, secret: Data()), .failure(.weakSecret))
    }

    func testIssuedInTheFutureIsRefused() throws {
        let data = try AIControlSeal.seal(port: 9222, now: now.addingTimeInterval(3600), secret: secret)
        XCTAssertEqual(AIControlSeal.open(data, now: now, secret: secret), .failure(.notYetValid))
    }

    func testPrivilegedPortIsRefused() throws {
        let data = try AIControlSeal.seal(port: 80, now: now, secret: secret)
        XCTAssertEqual(AIControlSeal.open(data, now: now, secret: secret), .failure(.badPort))
    }

    /// Review finding: the mock keychain's password is public; a grant made
    /// or opened with it is no grant.
    func testSealRefusesAWeakSecret() throws {
        let mock = Data("mock_password".utf8)
        XCTAssertThrowsError(try AIControlSeal.seal(port: 9222, secret: mock))
        let data = try AIControlSeal.seal(port: 9222, secret: secret)
        XCTAssertEqual(AIControlSeal.open(data, secret: mock), .failure(.weakSecret))
        XCTAssertEqual(AIControlSeal.open(data, secret: Data()), .failure(.weakSecret))
    }

    /// Review finding: APFS is case-insensitive; another spelling of the
    /// everyday folder is still the everyday folder.
    func testKindIgnoresCaseOfTheEverydayFolder() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("SydoraKind-\(UUID().uuidString)")
        let everyday = base.appendingPathComponent("Sydora")
        try FileManager.default.createDirectory(at: everyday, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let other = base.appendingPathComponent("SYDORA").path
        XCTAssertEqual(LaunchPolicy.kind(.init(isSelfTest: false, customDataDirectory: other,
                                               defaultDataDirectory: everyday.path)), .production)
        XCTAssertEqual(LaunchPolicy.kind(.init(isSelfTest: false, customDataDirectory: base.appendingPathComponent("Dev").path,
                                               defaultDataDirectory: everyday.path)), .development)
    }
}
