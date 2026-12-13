import AppKit
import ClipboardCore
import GanchoDesign
import GanchoKit
import SwiftUI

/// One-step MCP client connector: picks the client, board, scope, and expiry,
/// previews the exact JSON entry to be merged into the client's config file,
/// and writes it atomically with a `.bak` backup (or copies the snippet).
struct MCPConnectSheet: View {
    let boards: [Pinboard]
    let existingGrant: MCPClientGrant?
    let onCreateGrant:
        (
            _ clientName: String, _ scope: MCPAccessScope, _ accessMode: MCPAccessMode,
            _ board: Pinboard, _ timeScope: MCPTimeScope, _ expiresAt: Date
        ) -> MCPClientGrant?
    let onRollbackGrant: (UUID) -> Void
    let onConnected: (LocalizedStringResource) -> Void
    let onCancel: () -> Void

    @State private var client: MCPClientKind = .claudeDesktop
    @State private var scope: MCPAccessScope = .metadata
    @State private var accessMode: MCPAccessMode = .readOnly
    @State private var boardID: UUID?
    @State private var timeScope: MCPTimeScope = .lastWeek
    @State private var duration: ConnectDuration = .oneWeek
    @State private var errorMessage: String?
    @State private var isSubmitting = false
    @State private var executablePath: String = MCPClientEntry.resolvedExecutablePath(
        bundleURL: Bundle.main.bundleURL)

    var body: some View {
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.md) {
            Label("Connect MCP client", systemImage: "cable.connector")
                .font(.title2.bold())
                .accessibilityIdentifier("mcp-connect-sheet-header")

            Form {
                Picker("Client", selection: $client) {
                    ForEach(MCPClientKind.allCases) { kind in
                        Text(verbatim: kind.displayName).tag(kind)
                    }
                }
                .accessibilityIdentifier("mcp-connect-client-picker")

                if existingGrant == nil {
                    Picker("Board context", selection: $boardID) {
                        ForEach(boards) { board in
                            board.displayTitle.tag(Optional(board.id))
                        }
                    }
                    .accessibilityIdentifier("mcp-connect-board-picker")

                    Picker("Time window", selection: $timeScope) {
                        Text("Last hour").tag(MCPTimeScope.lastHour)
                        Text("Last day").tag(MCPTimeScope.lastDay)
                        Text("Last 7 days").tag(MCPTimeScope.lastWeek)
                        Text("Last 30 days").tag(MCPTimeScope.lastMonth)
                        Text("All time").tag(MCPTimeScope.allTime)
                    }
                    Picker("Content access", selection: $scope) {
                        Text("Metadata only").tag(MCPAccessScope.metadata)
                        Text("Marked clips").tag(MCPAccessScope.boards)
                        Text("Full content in context").tag(MCPAccessScope.all)
                    }
                    Picker("Actions", selection: $accessMode) {
                        Text("Read only").tag(MCPAccessMode.readOnly)
                        Text("Read and organize").tag(MCPAccessMode.readWrite)
                    }
                    Picker("Expires", selection: $duration) {
                        ForEach(ConnectDuration.allCases) { option in
                            Text(option.label).tag(option)
                        }
                    }
                }

                Section("Configuration preview") {
                    Text(verbatim: configURL.path)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(2)
                    Text(verbatim: previewEntry.previewJSON(containerKey: client.serversKey))
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(GanchoTokens.Spacing.xs)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color(nsColor: .textBackgroundColor))
                        )
                        .accessibilityIdentifier("mcp-connect-json-preview")
                }
            }
            .formStyle(.grouped)

            if let errorMessage {
                Text(verbatim: errorMessage)
                    .font(.footnote)
                    .foregroundStyle(GanchoTokens.Palette.danger)
                    .accessibilityIdentifier("mcp-connect-error")
            }

            HStack {
                Button("Cancel", action: onCancel)
                Spacer()
                Button("Copy JSON") {
                    copySnippet()
                }
                .disabled(isSubmitting || (existingGrant == nil && selectedBoard == nil))
                .accessibilityIdentifier("mcp-connect-copy-json-button")
                Button("Write configuration") {
                    writeConfiguration()
                }
                .keyboardShortcut(.defaultAction)
                .ganchoButtonStyle(.primary)
                .disabled(isSubmitting || (existingGrant == nil && selectedBoard == nil))
                .accessibilityIdentifier("mcp-connect-write-button")
            }
        }
        .padding(GanchoTokens.Spacing.lg)
        .frame(width: 540, height: existingGrant == nil ? 640 : 440)
        .onAppear {
            if let existingGrant,
                let matched = MCPClientKind.matching(clientName: existingGrant.safeClientName)
            {
                client = matched
            }
            boardID = boardID ?? boards.first?.id
        }
    }

    private var selectedBoard: Pinboard? {
        boardID.flatMap { id in boards.first(where: { $0.id == id }) }
    }

    private var configURL: URL {
        client.defaultConfigURL()
    }

    private var previewEntry: MCPClientEntry {
        if let existingGrant {
            return MCPClientEntry(command: executablePath, grantID: existingGrant.id)
        }
        return MCPClientEntry(
            command: executablePath, grantIDPlaceholder: "<generated-on-save>")
    }

    private func resolveGrant() -> (grant: MCPClientGrant, created: Bool)? {
        if let existingGrant { return (existingGrant, false) }
        guard let board = selectedBoard else { return nil }
        guard
            let created = onCreateGrant(
                client.displayName,
                scope,
                accessMode,
                board,
                timeScope,
                Date().addingTimeInterval(duration.interval))
        else { return nil }
        return (created, true)
    }

    private func copySnippet() {
        guard !isSubmitting else { return }
        isSubmitting = true
        guard let resolved = resolveGrant() else {
            isSubmitting = false
            return
        }
        let entry = MCPClientEntry(command: executablePath, grantID: resolved.grant.id)
        SystemPasteboardWriter().write(
            .text(entry.previewJSON(containerKey: client.serversKey)), asPlainText: true)
        onConnected("Copied")
    }

    private func writeConfiguration() {
        guard !isSubmitting else { return }
        isSubmitting = true
        errorMessage = nil

        let targetURL = configURL
        let containerKey = client.serversKey
        let probeEntry = previewEntry
        let resolvedExecutable = executablePath

        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    if FileManager.default.fileExists(atPath: targetURL.path) {
                        let existing = try Data(contentsOf: targetURL)
                        _ = try MCPClientConfigWriter.merge(
                            existingData: existing, entry: probeEntry, containerKey: containerKey)
                    }
                }.value

                guard let resolved = resolveGrant() else {
                    isSubmitting = false
                    return
                }
                let entry = MCPClientEntry(command: resolvedExecutable, grantID: resolved.grant.id)
                do {
                    try await Task.detached(priority: .userInitiated) {
                        _ = try MCPClientConfigWriter.write(
                            entry: entry, to: targetURL, containerKey: containerKey)
                    }.value
                } catch {
                    if resolved.created {
                        onRollbackGrant(resolved.grant.id)
                    }
                    throw error
                }
                onConnected("Client configuration updated")
            } catch {
                errorMessage = error.localizedDescription
                isSubmitting = false
            }
        }
    }

    private enum ConnectDuration: String, CaseIterable, Identifiable {
        case oneHour, oneDay, oneWeek, oneMonth

        var id: String { rawValue }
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
}
