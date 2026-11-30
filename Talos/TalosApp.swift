import AppKit
import Foundation
import SwiftUI
import TalosAdapters
import TalosCore
import TalosOrchestration
import TalosPersistence
import TalosProjectLibrary
import TalosSafeguards
import TalosUI

/// Otherwise deliberately empty except for the approval-prompt and denied-notice hosts — log and transcript
/// export, and the terminal/IDE hand-off, are File-menu commands rather than bespoke controls, so VoiceOver,
/// keyboard reach, and contrast come from `NSSavePanel`/`NSAlert`/`NSOpenPanel`; the approval prompt is the
/// first Talos-authored surface, so its menu commands are wired here too.
/// https://github.com/CalixtoTheBugHunter/talos/wiki/Foundations-Interaction-and-Keyboard#menus-carry-the-shortcuts
@main
struct TalosApp: App {
    @State private var approvalPromptCenter = ApprovalPromptCenter()
    @State private var boardConflictPromptCenter = BoardConflictPromptCenter()
    @State private var deniedActionNoticeCenter = DeniedActionNoticeCenter()
    @State private var sessionStopCenter = SessionStopCenter()
    @State private var isGatedDecisionLogPresented = false
    @State private var gatedDecisionLogState: GatedDecisionLogViewModel.State = .loading
    @State private var sessionConsoleViewModel = SessionConsoleViewModel()
    /// The Monitor Screen, mapping token counts against the price table
    /// shipped with this build. Loads the selected project's records.
    @State private var monitorViewModel = MonitorCostViewModel(priceTable: .shipped)
    /// Bumped when the database opens and when a session is recorded — the
    /// events the Monitor and Chat History reload on, in place of a timer.
    /// https://github.com/CalixtoTheBugHunter/talos/wiki/Foundations-States-and-Feedback#nothing-polls
    @State private var monitorReloadToken = 0
    @State private var chatHistoryViewModel = ChatHistoryViewModel()
    @State private var isSessionConsoleTranscriptPresented = false
    /// `nil` until the local database has opened — the one real entry point
    /// the session composition root needs. Absent rather than defaulted on
    /// failure, so `ContentView` can disable starting a session instead of
    /// starting one against a database that never opened.
    /// https://github.com/CalixtoTheBugHunter/talos/wiki/Architecture-The-Orchestration-Boundary
    @State private var sessionComposer: SessionComposer?
    @State private var databaseOpenErrorMessage: String?
    @State private var navigation = ShellNavigationModel()

    private static let defaultWindowWidth: CGFloat = 1000
    private static let defaultWindowHeight: CGFloat = 680

    var body: some Scene {
        // `Window`, not `WindowGroup`: "Talos is one window", so the main
        // window is unique and there is never a second copy of it.
        // https://github.com/CalixtoTheBugHunter/talos/wiki/App-Shell-and-Navigation#one-window
        Window("Talos", id: "main") {
            AppShellView(
                composer: sessionComposer,
                composerUnavailableReason: databaseOpenErrorMessage,
                consoleViewModel: sessionConsoleViewModel,
                monitorViewModel: monitorViewModel,
                monitorReloadToken: monitorReloadToken,
                monitorRecords: monitorRecordsLoader,
                chatHistoryViewModel: chatHistoryViewModel,
                chatHistoryPage: chatHistoryPageLoader,
                chatHistoryTranscript: chatHistoryTranscriptLoader,
                deniedActionNoticeCenter: deniedActionNoticeCenter,
                navigation: navigation,
                isSessionConsolePresented: $isSessionConsoleTranscriptPresented
            )
            // The persisted text-size factor is applied at the shell root so
            // every surface inherits it, and it is restored across launch.
            // https://github.com/CalixtoTheBugHunter/talos/wiki/App-Shell-and-Navigation#what-is-restored-across-launch
            .talosTextSize()
            .approvalPromptHost(approvalPromptCenter)
            .boardConflictPromptHost(boardConflictPromptCenter)
            .deniedActionNoticeHost(deniedActionNoticeCenter)
            .sessionStopHost(sessionStopCenter)
            .sheet(isPresented: $isGatedDecisionLogPresented) {
                GatedDecisionLogView(
                    state: gatedDecisionLogState,
                    onRetry: {
                        TalosAppUITestSeeding.seedGatedDecisionLog(
                            state: $gatedDecisionLogState,
                            isPresented: $isGatedDecisionLogPresented
                        )
                    }
                )
            }
            .task {
                // Opened on its own, unawaited task: this does real disk I/O
                // (directory creation, `sqlite3_open_v2`, migrations) that
                // has nothing to do with the seeds below, and awaiting it
                // first measurably delayed every one of them past the fixed
                // waits `TalosUITests` seeds against.
                Task { await openLocalDatabase() }
                await TalosAppUITestSeeding.seedApprovalPrompt(into: approvalPromptCenter)
                await TalosAppUITestSeeding.seedBoardConflictPrompt(into: boardConflictPromptCenter)
                await TalosAppUITestSeeding.seedDeniedActionNotice(into: deniedActionNoticeCenter)
                TalosAppUITestSeeding.seedGatedDecisionLog(
                    state: $gatedDecisionLogState,
                    isPresented: $isGatedDecisionLogPresented
                )
                TalosAppUITestSeeding.seedSessionConsoleTranscript(
                    viewModel: sessionConsoleViewModel,
                    stopCenter: sessionStopCenter,
                    navigation: navigation,
                    isPresented: $isSessionConsoleTranscriptPresented
                )
                TalosAppUITestSeeding.seedMonitorCost(navigation: navigation)
                TalosAppUITestSeeding.seedChatHistory(navigation: navigation)
            }
            // Persist the window's frame under the user's control: SwiftUI's
            // implicit restoration is unreliable for a single `Window`, so the
            // frame is autosaved by name via AppKit. This touches only the
            // autosave name — never the size, style, or position — so it does
            // not fight `.windowResizability` or reshape the split view.
            // https://github.com/CalixtoTheBugHunter/talos/wiki/App-Shell-and-Navigation#what-is-restored-across-launch
            .background(WindowFrameAutosave(
                name: "TalosMainWindow",
                defaultSize: NSSize(width: Self.defaultWindowWidth, height: Self.defaultWindowHeight)
            ))
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .saveItem) {
                Button("Export Logs for Bug Report…") {
                    LogExportCommand.run()
                }
                Button("Export Session Transcript…") {
                    SessionTranscriptExportCommand.run(markdown: sessionConsoleViewModel.exportMarkdown())
                }.disabled(sessionConsoleViewModel.lines.isEmpty)
            }
            CommandGroup(after: .toolbar) {
                approveCommand
                denyCommand
                stopCommand
            }
            // Every surface is reachable from the View menu, and the two cycle
            // commands carry `⌘⌥→` / `⌘⌥←` beside them — "a keystroke with no
            // menu entry is one the accessibility gate cannot see".
            // https://github.com/CalixtoTheBugHunter/talos/wiki/Foundations-Interaction-and-Keyboard
            CommandGroup(after: .sidebar) {
                surfaceCommands
            }
            CommandGroup(after: .help) {
                StartingGuideMenuCommand()
            }
            HandOffCommands()
        }

        Settings {
            SettingsView()
        }

        // The one auxiliary window — the Starting Guide, "its own window, not a
        // sidebar surface", re-openable from the Help menu.
        // https://github.com/CalixtoTheBugHunter/talos/wiki/App-Shell-and-Navigation#every-surface-placed
        Window("Starting Guide", id: StartingGuideWindow.id) {
            StartingGuideWindowContent()
        }
    }

    /// The View-menu entries for the top-level surfaces: one command per
    /// surface, then the wrapping cycle commands. `⌘⌥→` / `⌘⌥←` move between
    /// surfaces in sidebar order and never change the selected project.
    /// https://github.com/CalixtoTheBugHunter/talos/wiki/App-Shell-and-Navigation#moving-between-surfaces
    @ViewBuilder
    private var surfaceCommands: some View {
        ForEach(ShellSurface.allCases) { surface in
            Button(surface.title) {
                navigation.selectedSurface = surface
            }
        }
        Divider()
        Button("Next Surface") {
            navigation.cycleForward()
        }
        .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
        Button("Previous Surface") {
            navigation.cycleBackward()
        }
        .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
    }

    /// Bound to the write-tier shortcut, and disabled — not just
    /// shortcut-less — while the pending request is irreversible: that tier
    /// is reachable "only by pointer, or by tabbing to the button [in the
    /// prompt itself] and activating it deliberately", so this menu command
    /// must not open a second path around that. See § Return never approves
    /// an irreversible action.
    /// https://github.com/CalixtoTheBugHunter/talos/wiki/Foundations-Interaction-and-Keyboard
    private var approveCommand: some View {
        Button("Approve") {
            if let pending = approvalPromptCenter.current {
                approvalPromptCenter.resolve(pending.id, with: .allowed)
            }
        }
        .keyboardShortcut(KeyboardShortcut(.return, modifiers: .command))
        .disabled(approvalPromptCenter.current == nil || approvalPromptCenter.current?.tier == .irreversible)
    }

    private var denyCommand: some View {
        Button("Deny") {
            if let pending = approvalPromptCenter.current {
                approvalPromptCenter.resolve(pending.id, with: .denied)
            }
        }
        .keyboardShortcut(.cancelAction)
        .disabled(approvalPromptCenter.current == nil)
    }

    /// The one app-scoped stop command, never a per-window copy: "`⌘.` is one
    /// app-scoped command, in the menu bar, with no per-window copy and no
    /// cross-window focus order to reason about" — bound here rather than on
    /// the visible control itself, so the guarantee does not depend on which
    /// view happens to be in the responder chain.
    /// https://github.com/CalixtoTheBugHunter/talos/wiki/App-Shell-and-Navigation#stop-stays-reachable
    private var stopCommand: some View {
        Button("Stop session") {
            sessionStopCenter.requestStop()
        }
        .keyboardShortcut(".", modifiers: .command)
        .disabled(!sessionStopCenter.isSessionRunning)
    }

    /// The Monitor's records for a project folder: the UI-test seed when one is
    /// set, otherwise the local database — or a failure while it is not open.
    private var monitorRecordsLoader: @Sendable (URL, DateInterval) async throws -> [StoredSessionRecord] {
        if let seed = TalosAppUITestSeeding.monitorCostSeedLoader {
            return seed
        }
        let database = sessionComposer?.database
        return { root, interval in
            guard let database else { throw MonitorDatabaseUnavailableError() }
            return try await SessionComposer.monitorRecords(database: database, projectRoot: root, interval: interval)
        }
    }

    /// Chat History's page and transcript loaders: the UI-test seed when one is
    /// set, otherwise the local database — or a failure while it is not open.
    private var chatHistoryPageLoader: ChatHistoryView.PageLoader {
        if let seed = TalosAppUITestSeeding.chatHistorySeedPageLoader {
            return seed
        }
        let database = sessionComposer?.database
        return { root, query, limit, cursor in
            guard let database else { throw MonitorDatabaseUnavailableError() }
            return try await SessionComposer.chatHistoryPage(
                database: database, projectRoot: root, query: query, limit: limit, after: cursor
            )
        }
    }

    private var chatHistoryTranscriptLoader: ChatHistoryView.TranscriptLoader {
        if let seed = TalosAppUITestSeeding.chatHistorySeedTranscriptLoader {
            return seed
        }
        let database = sessionComposer?.database
        return { root, sessionID in
            guard let database else { throw MonitorDatabaseUnavailableError() }
            return try await SessionComposer.chatHistoryTranscript(
                database: database, projectRoot: root, sessionID: sessionID
            )
        }
    }

    /// Opens the one local SQLite database every session record and gated
    /// decision is written to, applying every migration in the order each
    /// schema's own comment declares, then hands it to a fresh
    /// ``SessionComposer``. A failure here disables starting a
    /// session rather than starting one with nowhere to record it.
    @MainActor
    private func openLocalDatabase() async {
        do {
            let database = try await Database(
                url: DatabaseLocation.defaultDatabaseURL(),
                migrations: [
                    SessionRecordsSchema.migration,
                    GatedDecisionLogSchema.migration,
                    SessionTranscriptSchema.migration,
                    SessionRecordsSchema.cacheTokenColumnsMigration,
                    SessionRecordsSchema.overheadSourcesMigration,
                    SessionHistorySchema.migration
                ]
            )
            let composer = SessionComposer(
                database: database,
                stopCenter: sessionStopCenter,
                boardConflicts: boardConflictPromptCenter
            )
            composer.onSessionRecorded = { monitorReloadToken += 1 }
            sessionComposer = composer
            monitorReloadToken += 1
        } catch {
            databaseOpenErrorMessage = "Talos could not open its local database: \(error)"
        }
    }
}

/// The Help-menu command that re-opens the Starting Guide window. A small
/// `View` rather than a method because `openWindow` is an environment action,
/// reachable only from inside the view hierarchy the command builds.
/// https://github.com/CalixtoTheBugHunter/talos/wiki/Essential-Tools#starting-guide
private struct StartingGuideMenuCommand: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Starting Guide") {
            openWindow(id: StartingGuideWindow.id)
        }
    }
}

/// The export flow behind the "Export Logs for Bug Report…" menu command.
/// A free-standing type, not a method on `TalosApp`, because `App` is a
/// value type recreated by SwiftUI and this flow owns no state across runs.
@MainActor
enum LogExportCommand {
    static func run() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "talos-logs.txt"
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }

        Task.detached {
            let succeeded: Bool
            do {
                try LogExporter.export(to: url)
                succeeded = true
            } catch {
                succeeded = false
            }
            await MainActor.run { presentResult(succeeded: succeeded) }
        }
    }

    private static func presentResult(succeeded: Bool) {
        let alert = NSAlert()
        alert.messageText = succeeded ? "Logs Exported" : "Export Failed"
        alert.informativeText = succeeded
            ? "Talos's local logs from this session were saved to the location you chose."
            : "Talos could not read or save the local logs."
        alert.alertStyle = succeeded ? .informational : .warning
        alert.runModal()
    }
}

/// Enables AppKit frame autosave on the host window so the size and position
/// the user chose are restored on the next launch — and only ever changed by
/// the user. It sets **only** the autosave name; it never sets the size,
/// style mask, or position, so it neither fights `.windowResizability` nor
/// reshapes the `NavigationSplitView`. A zero-size background probe that
/// reaches its window once, on the main actor.
/// https://github.com/CalixtoTheBugHunter/talos/wiki/App-Shell-and-Navigation#what-is-restored-across-launch
private struct WindowFrameAutosave: NSViewRepresentable {
    let name: String
    let defaultSize: NSSize

    func makeNSView(context _: Context) -> NSView {
        let probe = NSView()
        DispatchQueue.main.async { Self.configure(probe.window, name: name, defaultSize: defaultSize) }
        return probe
    }

    func updateNSView(_: NSView, context _: Context) {
        // Configured once, from `makeNSView`; nothing to update.
    }

    private static func configure(_ window: NSWindow?, name: String, defaultSize: NSSize) {
        guard let window else { return }
        // On the first launch — before a frame is saved — open at the default
        // size instead of the content's own (larger) size; every launch after
        // restores the frame the user left. Only the size and autosave name are
        // touched, never the style mask, so this neither fights
        // `.windowResizability` nor reshapes the split view.
        let hasSavedFrame = UserDefaults.standard.string(forKey: "NSWindow Frame \(name)") != nil
        window.setFrameAutosaveName(name)
        if !hasSavedFrame {
            window.setContentSize(defaultSize)
            window.center()
        }
    }
}

/// The Monitor asked for records before the local database opened, or after it
/// failed to — shown as the Monitor's Failed state.
private struct MonitorDatabaseUnavailableError: Error {}
