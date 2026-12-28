import AppKit
import Foundation
import SwiftUI
import TalosOrchestration
@testable import TalosUI
import Testing

/// The window is `.contentMinSize`, so a surface's minimum is the window's
/// minimum: a transcript whose minimum tracks its length grows the window off
/// the screen. The window's frame is the user's.
/// https://github.com/CalixtoTheBugHunter/talos/wiki/App-Shell-and-Navigation#what-is-restored-across-launch
/// https://github.com/CalixtoTheBugHunter/talos/wiki/Decision-Log#engineering-decisions
@Suite("Chat history transcript sizing")
@MainActor
struct ChatHistoryTranscriptSizingTests {
    @Test("A long transcript never raises the window's minimum above the shell's floor")
    func longTranscriptKeepsTheFloor() async throws {
        let entries: [SessionTranscriptEntry] = (0 ..< 200).flatMap { index in
            [
                SessionTranscriptEntry.output("Line \(index) of a long agent output.\n"),
                .toolCall(id: "t\(index)", name: "Edit", targets: ["F\(index).swift"])
            ]
        }
        let row = ChatHistoryRow(
            id: UUID(), projectSummary: "Project: p", title: "assistant · claude-code",
            startedSummary: "Started", outcomeSummary: "Outcome", tokensSummary: "Tokens"
        )
        let host = NSHostingController(rootView: ChatHistoryTranscriptView(
            row: row,
            loadTranscript: { _ in ChatHistoryTranscript(entries: entries, decisions: []) },
            onBack: {
                // Sizing only; nothing navigates.
            }
        ))
        host.sizingOptions = [.minSize]
        let window = NSWindow(contentViewController: host)
        window.setContentSize(NSSize(width: 900, height: 600))
        // Lets the transcript's `.task` load and lay out its rows.
        try await Task.sleep(for: .milliseconds(300))
        window.layoutIfNeeded()

        #expect(host.sizeThatFits(in: .zero).height <= 260)
        #expect(window.contentMinSize.height <= 260)
    }
}
