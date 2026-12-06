@testable import MacBridgeLive
import Testing

/// Matching Messages handles to contact names, on made-up contacts.
@Suite("Handle index")
struct HandleIndexTests {
    @Test func phoneNumbersMatchAcrossFormats() {
        var index = HandleIndex()
        index.add(name: "Ada Lovelace", phones: ["650-555-0100"], emails: [])
        index.add(name: "Alan Turing", phones: ["+1 (415) 555-0199"], emails: [])
        index.add(name: "Grace Hopper", phones: ["+15105550142"], emails: [])
        let names = index.names(for: ["+16505550100", "4155550199", "+15105550142", "+12125550000"])
        #expect(names == ["+16505550100": "Ada Lovelace", "4155550199": "Alan Turing", "+15105550142": "Grace Hopper"])
    }

    @Test func emailsMatchWithoutCase() {
        var index = HandleIndex()
        index.add(name: "Ada Lovelace", phones: [], emails: ["Ada@Example.com"])
        #expect(index.names(for: ["ada@example.com", "bob@example.com"]) == ["ada@example.com": "Ada Lovelace"])
    }

    @Test func firstContactWinsAndShortCodesNeverMatch() {
        var index = HandleIndex()
        index.add(name: "First", phones: ["650-555-0100", "12345"], emails: [])
        index.add(name: "Second", phones: ["(650) 555-0100", "12345"], emails: [])
        #expect(index.names(for: ["+16505550100", "12345"]) == ["+16505550100": "First"])
    }
}
