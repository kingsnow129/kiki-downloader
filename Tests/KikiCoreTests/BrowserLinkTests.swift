import Foundation
import Testing
@testable import KikiCore

struct BrowserLinkTests {
    @Test
    func preservesURLAndRejectsUntrustedRequests() throws {
        let input = "https://example.com/file?q=hello%20world&token=a%2Bb"
        let link = try BrowserLink.make(from: input)
        #expect(try BrowserLink.parse(link).absoluteString == input)
        #expect(throws: (any Error).self) { try BrowserLink.make(from: "file:///etc/passwd") }
        #expect(throws: (any Error).self) { try BrowserLink.make(from: String(repeating: "a", count: 32_769)) }
        let duplicate = URL(string: "kiki-downloader://download?url=https%3A%2F%2Fexample.com&url=https%3A%2F%2Fexample.org")!
        #expect(throws: (any Error).self) { try BrowserLink.parse(duplicate) }
        let wrongHost = URL(string: "kiki-downloader://other?url=https%3A%2F%2Fexample.com")!
        #expect(throws: (any Error).self) { try BrowserLink.parse(wrongHost) }
    }
}
