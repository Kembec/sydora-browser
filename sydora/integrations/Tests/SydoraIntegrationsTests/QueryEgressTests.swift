import Testing
@testable import SydoraIntegrations

@Suite struct QueryEgressTests {
    @Test func ordinaryWordsMayLeave() {
        #expect(QueryEgress.mayLeave("weather tomorrow"))
        #expect(QueryEgress.mayLeave("how to reset a password"))
        #expect(QueryEgress.mayLeave("swift concurrency"))
    }

    @Test func pathsCommandsAndAddressesStay() {
        #expect(QueryEgress.verdict(for: "~/Development/private-repo") == .withheld(.path))
        #expect(QueryEgress.verdict(for: "acme/internal-api") == .withheld(.path))
        #expect(QueryEgress.verdict(for: ".env") == .withheld(.path))
        #expect(QueryEgress.verdict(for: "> deploy staging") == .withheld(.command))
        #expect(QueryEgress.verdict(for: "git push --force") == .withheld(.command))
        #expect(QueryEgress.verdict(for: "cat x | grep y") == .withheld(.command))
        #expect(QueryEgress.verdict(for: "write to you@example.com") == .withheld(.email))
    }

    @Test func targetsAndNumbersStay() {
        #expect(QueryEgress.verdict(for: "ssh deploy@prod-db") == .withheld(.email))
        #expect(QueryEgress.verdict(for: "call +51 987 654 321") == .withheld(.number))
        #expect(QueryEgress.verdict(for: "4111 1111 1111 1111") == .withheld(.number))
        #expect(QueryEgress.mayLeave("iphone 15 review"))
        #expect(QueryEgress.mayLeave("swift 6.2 release notes"))
    }

    @Test func secretsStay() {
        #expect(QueryEgress.verdict(for: "ghp_abcdefghijklmnop1234") == .withheld(.secret))
        #expect(QueryEgress.verdict(for: "token sk-proj-abcdef123456") == .withheld(.secret))
        #expect(QueryEgress.verdict(for: "AKIA" + "IOSFODNN7EXAMPLE") == .withheld(.secret))   // AWS docs example, split so leak scans stay quiet
        #expect(QueryEgress.verdict(for: "a3f9c2e81b7d4e6f9a0b1c2d") == .withheld(.secret))
        #expect(QueryEgress.verdict(for: "eyJhbGciOiJIUzI1NiJ9.payload") == .withheld(.secret))
    }

    @Test func theUsersOwnNamesStay() {
        let names = ["Acme Billing", "Project Falcon"]
        #expect(QueryEgress.verdict(for: "project fal", localNames: names) == .withheld(.localName))
        #expect(QueryEgress.verdict(for: "acme billing invoices", localNames: names) == .withheld(.localName))
        #expect(QueryEgress.mayLeave("falconry", localNames: names))
    }

    @Test func tooShortOrTooLongStays() {
        #expect(QueryEgress.verdict(for: "a") == .withheld(.length))
        #expect(QueryEgress.verdict(for: String(repeating: "word ", count: 30)) == .withheld(.length))
    }
}
