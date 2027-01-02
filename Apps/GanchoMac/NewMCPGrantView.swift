import ClipboardCore
import GanchoDesign
import GanchoKit
import SwiftUI

/// Approves one client for one board. A known client is also set up: Gancho
/// writes its configuration file, or copies the command that does it.
struct NewMCPGrantView: View {
    let onClose: () -> Void
    var onConnected: (URL?) -> Void = { _ in }

    @Environment(AppModel.self) private var model
    /// Nil for a client Gancho can't set up by itself.
    @State private var client: MCPClientKind? = .claudeDesktop
    @State private var clientName = ""
    @State private var scope = MCPAccessScope.metadata
    @State private var accessMode = MCPAccessMode.readOnly
    @State private var boardID: UUID?
    @State private var timeScope = MCPTimeScope.lastWeek
    @State private var duration = GrantDuration.oneWeek
    @State private var failure: LocalizedStringResource?
    @FocusState private var isClientNameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.md) {
            Label("Approve a local AI client", systemImage: "person.badge.key")
                .font(.title2.bold())
                .accessibilityIdentifier("mcp-new-client-header")
            Text("Choose the smallest context and shortest duration that client needs.")
                .foregroundStyle(.secondary)

            Form {
                clientSection
                policySection
                if let client { setupSection(client) }
            }
            .formStyle(.grouped)

            if !model.mcpConfig.isEnabled {
                Label(
                    "This also turns on local agent access for every client with a valid grant.",
                    systemImage: "power"
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            Label(
                "Secrets remain blocked. Read-write only permits organization inside this context.",
                systemImage: "lock.shield"
            )
            .font(.footnote)
            .foregroundStyle(.secondary)

            if let failure {
                Label {
                    Text(failure)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .font(.footnote)
                .foregroundStyle(GanchoTokens.Palette.danger)
                .accessibilityIdentifier("mcp-connect-error")
            }

            HStack {
                Button("Cancel", action: onClose)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("mcp-cancel-grant-button")
                Spacer()
                Button(submitLabel, action: submit)
                    .keyboardShortcut(.defaultAction)
                    .ganchoButtonStyle(.primary)
                    .disabled(board == nil || (client == nil && trimmedClientName.isEmpty))
                    .accessibilityIdentifier("mcp-create-grant-button")
            }
            .buttonStyle(GanchoButtonStyle(.secondary))
        }
        .padding(GanchoTokens.Spacing.lg)
        .frame(width: 540, height: 660)
        .onAppear { boardID = boardID ?? model.boards.first?.id }
        .onChange(of: client) {
            failure = nil
        }
    }

    private var clientSection: some View {
        Section {
            Picker("Client", selection: $client) {
                ForEach(MCPClientKind.allCases) { kind in
                    Text(verbatim: kind.displayName).tag(Optional(kind))
                }
                Divider()
                Text("Other").tag(MCPClientKind?.none)
            }
            .accessibilityIdentifier("mcp-new-client-picker")
            if client == nil {
                TextField("Client name", text: $clientName)
                    .focused($isClientNameFocused)
                    .onAppear { isClientNameFocused = true }
                    .accessibilityIdentifier("mcp-new-client-name-field")
            }
        }
    }

    private var policySection: some View {
        Section {
            Picker("Board context", selection: $boardID) {
                ForEach(model.boards) { board in
                    board.displayTitle.tag(Optional(board.id))
                }
            }
            .accessibilityIdentifier("mcp-new-client-board-picker")
            Picker("Time window", selection: $timeScope) {
                Text("Last hour").tag(MCPTimeScope.lastHour)
                Text("Last day").tag(MCPTimeScope.lastDay)
                Text("Last 7 days").tag(MCPTimeScope.lastWeek)
                Text("Last 30 days").tag(MCPTimeScope.lastMonth)
                Text("All time").tag(MCPTimeScope.allTime)
            }
            .accessibilityIdentifier("mcp-new-client-time-picker")
            Picker("Content access", selection: $scope) {
                Text("Metadata only").tag(MCPAccessScope.metadata)
                Text("Marked clips").tag(MCPAccessScope.boards)
                Text("Full content in context").tag(MCPAccessScope.all)
            }
            .accessibilityIdentifier("mcp-new-client-scope-picker")
            Picker("Actions", selection: $accessMode) {
                Text("Read only").tag(MCPAccessMode.readOnly)
                Text("Read and organize").tag(MCPAccessMode.readWrite)
            }
            .accessibilityIdentifier("mcp-new-client-access-picker")
            Picker("Expires", selection: $duration) {
                ForEach(GrantDuration.allCases) { duration in
                    Text(duration.label).tag(duration)
                }
            }
            .accessibilityIdentifier("mcp-new-client-expires-picker")
        }
    }

    private func setupSection(_ client: MCPClientKind) -> some View {
        let entry = model.previewMCPEntry()
        let configURL = model.mcpClientConfigURL(for: client)
        return Section {
            Text(verbatim: entry.setupText(for: client))
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .accessibilityIdentifier("mcp-connect-preview")
            if client == .codex {
                Text(
                    "This replaces Gancho's settings in Codex. To keep them, change only --grant in config.toml."
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("mcp-codex-replace-note")
            }
        } header: {
            if let configURL {
                Text("Will be added to \((configURL.path as NSString).abbreviatingWithTildeInPath)")
            } else {
                Text("Command to run in Terminal")
            }
        }
    }

    private var submitLabel: LocalizedStringKey {
        guard let client else { return "Create grant" }
        return client.configURL() == nil ? "Approve and copy command" : "Connect"
    }

    private var trimmedClientName: String {
        clientName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var board: Pinboard? {
        boardID.flatMap { id in model.boards.first(where: { $0.id == id }) }
    }

    private func submit() {
        guard let board else { return }
        guard let client else {
            model.createMCPGrant(
                clientName: trimmedClientName, scope: scope, accessMode: accessMode, board: board,
                timeScope: timeScope, expiresAt: Date().addingTimeInterval(duration.interval))
            onConnected(nil)
            onClose()
            return
        }
        do {
            let result = try model.connectMCPClient(
                MCPClientConnection(
                    client: client, board: board, scope: scope, accessMode: accessMode,
                    timeScope: timeScope, lifetime: duration.interval))
            if let command = result.entry.setupCommand(for: client) {
                SystemPasteboardWriter().write(.text(command), asPlainText: true)
                model.toasts.show(GanchoToast(message: "Copied"))
            } else {
                model.toasts.show(
                    GanchoToast(message: "Connected. Restart \(client.displayName) to use it."))
            }
            onConnected(result.backup)
            onClose()
        } catch MCPClientConfigError.unexpectedFormat {
            failure =
                "Gancho can’t read \(client.displayName)’s configuration file. Nothing was changed."
        } catch {
            failure = "Couldn’t connect \(client.displayName). Nothing was changed."
        }
    }
}

enum GrantDuration: CaseIterable, Identifiable {
    case oneHour, oneDay, oneWeek, oneMonth

    var id: Self { self }
    var interval: TimeInterval {
        switch self {
        case .oneHour: 60 * 60
        case .oneDay: 24 * 60 * 60
        case .oneWeek: 7 * 24 * 60 * 60
        case .oneMonth: 30 * 24 * 60 * 60
        }
    }
    var label: LocalizedStringKey {
        switch self {
        case .oneHour: "1 hour"
        case .oneDay: "1 day"
        case .oneWeek: "7 days"
        case .oneMonth: "30 days"
        }
    }
}
