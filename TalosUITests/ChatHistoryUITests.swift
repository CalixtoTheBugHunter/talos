import XCTest

/// Chat History through the real, mounted surface with seeded sessions: rows
/// carry their fields, Return opens a transcript showing a tool call with its
/// logged decision, Back returns to the list, and the surface passes the
/// structural accessibility audit.
/// https://github.com/CalixtoTheBugHunter/talos/wiki/Essential-Tools#chat-history-management
final class ChatHistoryUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testReturnOpensATranscriptWithItsLoggedDecisionAndBackReturnsToTheList() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TALOS_UI_TEST_CHAT_HISTORY"] = "1"
        app.launch()

        let succeeded = text(containing: "Outcome: Succeeded — the agent exited cleanly", in: app)
        XCTAssertTrue(succeeded.waitForExistence(timeout: 5), "a recorded session is listed with its outcome")
        XCTAssertTrue(
            text(containing: "Outcome: Denied — recorded as denied, not as an error", in: app).exists,
            "a denied session reads as denied, not as an error"
        )
        XCTAssertTrue(text(containing: "Project: ui-test-project", in: app).exists, "each row names its project")
        try assertNoTalosOwnAccessibilityIssues(on: app)

        // Selects the row by its own frame; the combined row exposes no hit
        // point of its own. Opening it is then the keyboard's Return.
        succeeded.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        app.typeKey(.return, modifierFlags: [])

        XCTAssertTrue(
            text(containing: "Reading the deployment notes.", in: app).waitForExistence(timeout: 5),
            "Return opens the selected session's transcript"
        )
        let decision = text(containing: "Allowed. Edit NOTES.md. Write.", in: app)
        XCTAssertTrue(decision.exists, "the tool call shows the decision the gate logged for it, in words")

        app.buttons["Back to Chat History"].click()
        XCTAssertTrue(succeeded.waitForExistence(timeout: 5), "Back returns to the session list")
    }

    /// SwiftUI text surfaces its string in `value` on this platform, with an
    /// empty `label` — so match a substring of either.
    @MainActor
    private func text(containing substring: String, in app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(
            NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", substring, substring)
        ).firstMatch
    }

    /// Filtered to Talos-authored element types, as the Monitor's own audit is.
    @MainActor
    private func assertNoTalosOwnAccessibilityIssues(on app: XCUIApplication) throws {
        var talosOwnIssues: [XCUIAccessibilityAuditIssue] = []
        try app.performAccessibilityAudit(for: .all.subtracting(.contrast)) { issue in
            guard let elementType = issue.element?.elementType,
                  elementType == .staticText || elementType == .button
            else {
                return true
            }
            talosOwnIssues.append(issue)
            return true
        }
        for issue in talosOwnIssues {
            print("ACCESSIBILITY AUDIT ISSUE: \(issue)")
        }
        XCTAssertTrue(talosOwnIssues.isEmpty, "\(talosOwnIssues.count) accessibility issue(s) on Talos's own elements")
    }
}
