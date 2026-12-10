import Testing
@testable import SydoraIntegrations

@Suite struct ServiceRegistryTests {
    @Test func promptsAreNotKept() {
        #expect(ServiceRegistry.persistableURL("https://claude.ai/new?q=secret%20plan") == "https://claude.ai/new")
        #expect(ServiceRegistry.persistableURL("https://chatgpt.com/?q=a%20%26%20b") == "https://chatgpt.com/")
        #expect(ServiceRegistry.persistableURL("https://chatgpt.com/?prompt=x&model=gpt") == "https://chatgpt.com/?model=gpt")
        #expect(ServiceRegistry.persistableURL("https://www.perplexity.ai/search?q=x") == "https://www.perplexity.ai/search")
        #expect(ServiceRegistry.carriesPrompt("https://claude.ai/new?q=x"))
    }

    @Test func otherAddressesStayUnchanged() {
        // Not a prompt entry: a conversation, another path, another site.
        for url in ["https://claude.ai/chat/0b5c", "https://claude.ai/new", "https://claude.ai/project/1?q=keep",
                    "https://chatgpt.com/c/123?q=x", "https://www.google.com/search?q=x",
                    "https://notclaude.ai/new?q=x", "https://linear.app/team/issue/ENG-1?q=x",
                    "not a url", "https://gemini.google.com/app?q=x"] {
            #expect(ServiceRegistry.persistableURL(url) == url, "\(url)")
            #expect(!ServiceRegistry.carriesPrompt(url))
        }
    }

    @Test func hostsMatchSubdomainsOnly() {
        #expect(ServiceRegistry.service(for: "https://linear.app/acme/issue/ENG-1")?.id == "linear")
        #expect(ServiceRegistry.service(for: "https://us-east-1.console.aws.amazon.com/cloudwatch")?.id == "aws")
        #expect(ServiceRegistry.service(for: "https://acme.awsapps.com/start")?.id == "aws")
        #expect(ServiceRegistry.service(for: "https://evil-linear.app/") == nil)
        #expect(ServiceRegistry.service(for: "https://linear.app.evil.example/") == nil)
    }

    @Test func everyKindOfTheMatrixIsDeclared() {
        let ids = Set(ServiceRegistry.all.map(\.id))
        for id in ["linear", "chatgpt", "claude", "gemini", "cloudflare", "gcp", "aws", "azure"] {
            #expect(ids.contains(id))
        }
        #expect(ids.count == ServiceRegistry.all.count, "ids are unique")
    }
}
