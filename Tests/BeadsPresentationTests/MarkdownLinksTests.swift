import BeadsPresentation
import Foundation
import Testing

@Suite("Markdown link safety")
struct MarkdownLinksTests {
    @Test("allows http, https, and mailto links with valid destinations")
    func allowedLinks() throws {
        let allowed = [
            "https://github.com/dvhthomas/beady",
            "http://example.com/a?b=1",
            "HTTPS://EXAMPLE.COM",
            "mailto:dev@example.com",
        ]
        for raw in allowed {
            let url = try #require(URL(string: raw))
            #expect(MarkdownLinks.allows(url), Comment(rawValue: raw))
        }
    }

    @Test("rejects non-web schemes, relative URLs, hostless http(s), and empty mailto")
    func rejectedLinks() throws {
        let rejected = [
            "file:///System/Applications/Calculator.app",
            "javascript:alert(1)",
            "ssh://host/repo",
            "shortcuts://run-shortcut?name=x",
            "tel:+15551234",
            "foo/bar",
            "https://",
            "http://",
            "mailto:",
        ]
        for raw in rejected {
            let url = try #require(URL(string: raw))
            #expect(!MarkdownLinks.allows(url), Comment(rawValue: raw))
        }
    }
}
