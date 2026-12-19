import XCTest

extension XCTestCase {
    // A fresh simulator can drop or reorder a burst of non-ASCII keys on the
    // first keyboard transition. Do not submit a different question as a
    // test of routing, consent, or remote call counts.
    @MainActor
    func enter(_ question: String, in field: XCUIElement) {
        field.tap()
        var expected = ""
        for character in question {
            expected.append(character)
            field.typeText(String(character))
            let typed = NSPredicate(format: "value == %@", expected)
            XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: typed, evaluatedWith: field)], timeout: 4),
                           .completed, "Typed text must exactly match the synthetic question")
        }
    }
}
