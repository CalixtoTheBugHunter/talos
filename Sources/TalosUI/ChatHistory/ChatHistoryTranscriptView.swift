import SwiftUI
import TalosOrchestration

/// A recorded session's transcript and the gate decisions logged for it — what
/// the transcript view reads back for one session.
public struct ChatHistoryTranscript: Equatable, Sendable {
    public let entries: [SessionTranscriptEntry]
    public let decisions: [StoredGatedDecisionEntry]

    public init(entries: [SessionTranscriptEntry], decisions: [StoredGatedDecisionEntry]) {
        self.entries = entries
        self.decisions = decisions
    }
}

/// Reads one recorded session's transcript and logged decisions by its id.
public typealias ChatHistoryTranscriptProvider = @Sendable (UUID) async throws -> ChatHistoryTranscript

/// A recorded session, read-only: agent output and each tool call with the
/// decision the gate logged for it. Replays through the console's own
/// ``SessionConsoleViewModel/preload(_:decisions:)`` and renderers, so a
/// transcript reads the same here as it did live. No input line — this is
/// reading history, not resuming it.
/// https://github.com/CalixtoTheBugHunter/talos/wiki/Session-Console#what-it-is
struct ChatHistoryTranscriptView: View {
    let row: ChatHistoryRow
    let loadTranscript: ChatHistoryTranscriptProvider
    let onBack: () -> Void

    private enum Phase: Equatable {
        case loading
        case ready
        case empty
        case failed
    }

    /// The floor `ContentView` and the Session Console declare.
    private static let minimumWidth: CGFloat = 420
    private static let minimumHeight: CGFloat = 260

    @State private var phase: Phase = .loading
    /// Replaying a stored transcript is not new output, so nothing is announced
    /// — the user reads it by navigating, as any other text.
    @State private var console = SessionConsoleViewModel(announcer: SilentAnnouncer())

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            content
        }
        // Under `.contentMinSize` the window's minimum comes from content, so
        // without this floor a long transcript grows the window past the screen.
        .frame(
            minWidth: Self.minimumWidth,
            maxWidth: .infinity,
            minHeight: Self.minimumHeight,
            maxHeight: .infinity,
            alignment: .topLeading
        )
        .navigationTitle("Chat History")
        .task(id: row.id) {
            phase = .loading
            do {
                let transcript = try await loadTranscript(row.id)
                guard !Task.isCancelled else { return }
                console.preload(transcript.entries, decisions: transcript.decisions)
                phase = transcript.entries.isEmpty ? .empty : .ready
            } catch {
                guard !Task.isCancelled else { return }
                phase = .failed
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading) {
            Button("Back to Chat History", systemImage: "chevron.backward", action: onBack)
                .accessibilityHint("Returns to the session list")
            Text(verbatim: row.title)
                .font(.headline)
            Text(verbatim: "\(row.projectSummary) · \(row.startedSummary)")
                .foregroundStyle(.secondary)
            Text(verbatim: row.outcomeSummary)
            Text(verbatim: row.tokensSummary)
                .foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding()
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .loading:
            HStack {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityHidden(true)
                Text(verbatim: "Reading this session's transcript.")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .empty:
            ContentUnavailableView(
                "No transcript recorded",
                systemImage: "text.alignleft",
                description: Text(verbatim: "This session produced no output and made no tool calls.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed:
            HStack {
                Image(systemName: "exclamationmark.triangle")
                    .accessibilityHidden(true)
                Text(verbatim: "Talos could not read this session's transcript. Nothing was changed.")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .ready:
            ScrollView {
                LazyVStack(alignment: .leading) {
                    ForEach(console.lines) { line in
                        transcriptRow(line)
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// Output through the console's renderer registry; a tool call through the
    /// console's own row, which shows the logged decision in words and a symbol.
    /// A replayed call is never pending, so `onDecide` has nothing to resolve.
    @ViewBuilder
    private func transcriptRow(_ line: SessionConsoleLine) -> some View {
        switch line.content {
        case let .output(element):
            console.renderers.view(for: element)
                .accessibilityHidden(element.payload.isEmpty)
        case let .toolCall(call):
            SessionConsoleToolCallRow(call: call) { _ in
                // A replayed call is never pending, so there is nothing to decide.
            }
        case let .userMessage(text):
            Text(verbatim: text)
        }
    }
}

private struct SilentAnnouncer: SessionConsoleAnnouncing {
    func announce(_: String) {
        // A replayed transcript announces nothing.
    }
}
