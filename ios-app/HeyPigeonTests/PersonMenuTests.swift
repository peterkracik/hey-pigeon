// The people in an open message's header (docs/specs/people-in-a-message.md):
// who a message went to, in what order; Search mail from them; Block
// from a message's sender; the list going empty under an action; and
// a bare address in an HTML body becoming a mailto: link.

import Foundation
import Testing
import WebKit
@testable import HeyPigeon

struct PersonMenuRuleTests {
    /// R3: To before Cc, each address once whatever its case, none empty.
    @Test func everyoneAMessageWentToIsToThenCcOnce() {
        let people = ThreadDetail.people(
            to: ["ana@acme.test", "", "Bob@acme.test"], cc: ["bob@acme.test", "cleo@acme.test"])
        #expect(people == ["ana@acme.test", "Bob@acme.test", "cleo@acme.test"])
        #expect(ThreadDetail.people(to: [], cc: []).isEmpty)
    }

    /// R6: only the action that took the last row, with no page left to
    /// load and no parcel card, empties the list.
    @Test func onlyTheLastRowLeavingClearsTheList() {
        #expect(AppModel.clearsList(had: true, left: 0, hasMore: false, parcels: 0))
        #expect(!AppModel.clearsList(had: false, left: 0, hasMore: false, parcels: 0))
        #expect(!AppModel.clearsList(had: true, left: 1, hasMore: false, parcels: 0))
        #expect(!AppModel.clearsList(had: true, left: 0, hasMore: true, parcels: 0))
        #expect(!AppModel.clearsList(had: true, left: 0, hasMore: false, parcels: 1))
    }
}

@MainActor
struct PersonMenuModelTests {
    let model = AppModel(engine: MockEngine())

    /// R4: the search opens with the From filter on that person and no
    /// words, over the list it was asked from.
    @Test func searchMailFromSetsTheFromFilter() {
        model.searchText = "left over"
        model.searchMail(from: "Ana@Acme.test", name: "Ana Novak")
        #expect(model.tab == .search)
        #expect(model.searchText.isEmpty)
        #expect(model.searchFilters.from == SearchPerson(name: "Ana Novak", address: "ana@acme.test"))
        #expect(model.searchOrigin == .inbox)
        // A sender with no name is searched by the address.
        model.searchMail(from: "noreply@shop.test", name: "")
        #expect(model.searchFilters.from?.name == "noreply@shop.test")
    }

    /// R5: Block is offered once per address, never for nothing.
    @Test func aSenderCanBeBlockedOnce() {
        #expect(model.blockable("") == nil)
        #expect(model.blockable("Spam@Shop.test") == "spam@shop.test")
        model.block(sender: "spam@shop.test", row: nil)
        #expect(model.blockable("SPAM@shop.test") == nil)
    }
}

/// R7: a bare address in an HTML body is a mailto: link, a URL stays a
/// web link (an address inside it is the URL's), and text already in a
/// link is left alone.
@MainActor
struct LinkifyAddressTests {
    @Test func aBareAddressBecomesAMailtoLink() async throws {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 400), configuration: config)
        let html = #"<p>Write to ana.novak@acme.test, or see https://acme.test/team@2026 and <a href="https://acme.test">bob@acme.test</a>.</p>"#
        web.loadHTMLString(html, baseURL: nil)
        // The page has loaded once its body is there; never wait forever.
        var ready = false
        for _ in 0..<100 where !ready {
            try await Task.sleep(for: .milliseconds(100))
            ready = ((try? await web.evaluateJavaScript("document.body ? 'y' : ''")) as? String) == "y"
        }
        try #require(ready, "the page did not load")
        let links = (try? await web.evaluateJavaScript(MailDocument.linkifyScript
            + "JSON.stringify(Array.from(document.querySelectorAll('a')).map(function (a) { return a.getAttribute('href'); }))")) as? String
        #expect(links == #"["mailto:ana.novak@acme.test","https://acme.test/team@2026","https://acme.test"]"#)
    }
}
