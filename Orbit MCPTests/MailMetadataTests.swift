import Foundation
import Testing
@testable import Orbit_MCP

@Suite("Mail metadata")
struct MailMetadataTests {
    @Test func decodesAttachmentNameAndPrefersMailType() {
        let source = """
        Content-Type: multipart/mixed; boundary="fixture"

        --fixture
        Content-Type: application/pdf
        Content-Disposition: attachment;
         filename*=UTF-8''sample%20file.pdf

        ZGF0YQ==
        --fixture--
        """
        let parts = MailMIME.parts(source)
        var file = MailFile(name: "sample file.pdf", mimeType: "", sizeBytes: 64, downloaded: false)
        #expect(MailMIME.resolve(file, parts).mimeSource == "header")
        #expect(MailMIME.resolve(file, [:]).mimeSource == "extension")
        file.mimeType = "image/png"
        #expect(MailMIME.resolve(file, parts).mimeType == "image/png")
    }

    @Test func cachedSearchRespectsAccountAndTracksCoverage() throws {
        let index = try MailIndex(memory: true)
        let item = MessageSummary(id: "1", account: "Fixture", mailbox: "INBOX", subject: "Sample",
                                  sender: "sender@example.invalid", dateSent: nil, dateReceived: nil,
                                  isRead: false, isFlagged: false)
        let page = MailPage(items: [item], scanned: 1, totalInMailbox: 1, nextOffset: nil)
        try index.store(page, "Fixture", "INBOX", 0, false, [1])
        let match = try index.search(.init(account: "Fixture", query: "sample"), nil, nil)
        #expect(match.items.map(\.id) == ["1"])
        #expect(match.coverage?.first?.indexed == 1)
        let other = try index.search(.init(account: "Other"), nil, nil)
        #expect(other.items.isEmpty)
        try index.retainAccounts([])
        let empty = try index.search(.init(), nil, nil)
        #expect(empty.coverage?.isEmpty == true)
    }
}
