// The people in an open message's header (docs/specs/people-in-a-message.md):
// who a message went to, in what order; Search mail from them; Block
// from a message's sender; the list going empty under an action. A bare
// address becoming a mailto: link is RenderTests' (a real page load).

import Foundation
import Testing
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
