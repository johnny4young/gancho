import Foundation
import GanchoKit

/// Runs MCP tools against a live, per-client grant. Authorization is resolved
/// before every call, so disabling MCP, expiry, or one-click revoke affects an
/// already-running stdio process without restart.
public struct MCPToolRunner: Sendable {
    private let store: any MCPClipStore
    private let grantProvider: @Sendable () async -> MCPGrantResolution
    private let log: @Sendable (MCPAccessEvent) async -> Void
    private let now: @Sendable () -> Date
    private let requiresContextPack: Bool

    /// Static-policy convenience for focused tests and embedded callers. The
    /// production CLI uses the live grant-provider initializer below. `accessMode`
    /// defaults to `.readOnly` — least privilege by default, so an embedded
    /// caller that omits it can never silently gain write access; a caller that
    /// needs writes must ask for `.readWrite` explicitly.
    public init(
        store: any MCPClipStore,
        scope: MCPAccessScope,
        accessMode: MCPAccessMode = .readOnly,
        log: @escaping @Sendable (MCPAccessEvent) async -> Void = { _ in }
    ) {
        let grant = MCPClientGrant(
            clientName: "Embedded client", scope: scope, accessMode: accessMode)
        self.init(
            store: store,
            grantProvider: { .active(grant) },
            log: log,
            requiresContextPack: false)
    }

    public init(
        store: any MCPClipStore,
        grantProvider: @escaping @Sendable () async -> MCPGrantResolution,
        log: @escaping @Sendable (MCPAccessEvent) async -> Void = { _ in },
        now: @escaping @Sendable () -> Date = { .now },
        requiresContextPack: Bool = true
    ) {
        self.store = store
        self.grantProvider = grantProvider
        self.log = log
        self.now = now
        self.requiresContextPack = requiresContextPack
    }

    public func grantResolution() async -> MCPGrantResolution {
        await grantProvider()
    }

    public func call(tool name: String, arguments: JSONValue) async -> MCPToolResult {
        guard let tool = MCPToolName(rawValue: name) else {
            return MCPToolResult(text: "Unknown tool: \(JSONRPCError.echoed(name))", isError: true)
        }

        let resolution = await grantProvider()
        guard case .active(let grant) = resolution else {
            await record(tool, resolution: resolution, denial: resolution.denialReason)
            return MCPToolResult(text: denialMessage(for: resolution), isError: true)
        }
        if tool.mutatesStore, !grant.accessMode.allowsWrites {
            await record(tool, grant: grant, denial: .readOnly)
            return MCPToolResult(
                text: "This client is read-only. Approve write access in Gancho Settings.",
                isError: true)
        }

        do {
            switch tool {
            case .searchClips:
                return try await searchClips(
                    arguments.decoded(as: SearchClipsArgs.self), grant: grant)
            case .getClip:
                return try await getClip(arguments.decoded(as: GetClipArgs.self), grant: grant)
            case .createPin:
                return try await createPin(
                    arguments.decoded(as: CreatePinArgs.self), grant: grant)
            case .pasteStack:
                return try await pasteStack(
                    arguments.decoded(as: PasteStackArgs.self), grant: grant)
            case .listBoards:
                return try await listBoards(grant: grant)
            }
        } catch is DecodingError {
            await record(tool, grant: grant, denial: .invalidArguments)
            return MCPToolResult(
                text: "Invalid arguments for \(name). Check the tool's input schema.",
                isError: true)
        } catch {
            // Storage errors can carry paths or database details. Keep the
            // wire result and the ledger deliberately content-free.
            await record(tool, grant: grant, denial: .toolFailure)
            return MCPToolResult(text: "\(name) failed.", isError: true)
        }
    }

    // MARK: - Tools

    private func searchClips(
        _ args: SearchClipsArgs,
        grant: MCPClientGrant
    ) async throws -> MCPToolResult {
        let metadataOnly = grant.scope == .metadata
        if metadataOnly, Self.mode(args.mode) == .regex {
            await record(.searchClips, grant: grant, denial: .scope)
            return MCPToolResult(
                text: "Regex search needs content access approved in Gancho Settings.",
                isError: true)
        }
        guard let pack = grant.contextPack, pack.isExplicit else {
            if !requiresContextPack {
                let query = ClipSearchQuery(
                    text: args.query,
                    mode: Self.mode(args.mode),
                    kinds: ClipContentKind.unmaskedKinds,
                    markedOnly: grant.scope == .boards,
                    excludesSensitive: true,
                    metadataOnly: metadataOnly)
                var hits = try await store.search(query, limit: min(max(args.limit ?? 25, 1), 100))
                hits.removeAll(where: ClipSafePresentation.requiresMasking)
                let summaries = hits.map { ClipSummary(item: $0) }
                await record(.searchClips, grant: grant, count: summaries.count)
                return ok(
                    SearchResult(
                        clips: summaries, count: summaries.count, scope: grant.scope.rawValue))
            }
            await record(.searchClips, grant: grant, denial: .outsideContext)
            return MCPToolResult(text: "This client has no approved context pack.", isError: true)
        }

        let limit = min(max(args.limit ?? 25, 1), 100)
        let currentTime = now()
        let searchable = try await searchableIDs(in: pack, grant: grant)
        let reviewed: Set<UUID> =
            searchable?.filter { !pack.representations(of: $0).isEmpty } ?? []
        var query = ClipSearchQuery(
            text: args.query,
            mode: Self.mode(args.mode),
            kinds: ClipContentKind.unmaskedKinds,
            dateRange: pack.timeScope.lowerBound(relativeTo: currentTime).map { $0...currentTime },
            boardID: pack.boardID,
            markedOnly: grant.scope == .boards,
            includedIDs: searchable?.subtracting(reviewed),
            excludesSensitive: true,
            metadataOnly: metadataOnly)
        // A selected board is already stronger than broad "marked" scope and
        // avoids an unnecessary second condition on the same junction table.
        if pack.boardID != nil { query.markedOnly = false }

        let hits = try await contextHits(
            query, among: reviewed, in: pack, grant: grant, limit: limit)
        let summaries = hits.map { ClipSummary(item: $0, in: pack) }
        await record(.searchClips, grant: grant, count: summaries.count)
        return ok(
            SearchResult(clips: summaries, count: summaries.count, scope: grant.scope.rawValue))
    }

    private func getClip(_ args: GetClipArgs, grant: MCPClientGrant) async throws -> MCPToolResult {
        guard let id = UUID(uuidString: args.id) else {
            await record(.getClip, grant: grant)
            return MCPToolResult(text: "No clip with that id.", isError: true)
        }
        switch try await readForMCP(id: id, grant: grant) {
        case .missing:
            await record(.getClip, grant: grant)
            return MCPToolResult(text: "No clip with that id.", isError: true)
        case .outsideContext:
            // Same message as a genuine miss so a scoped client can't use the
            // reply to tell "exists but outside my context" from "doesn't exist"
            // — that would leak clip existence across the whole history. The
            // ledger still records the real .outsideContext reason.
            await record(.getClip, grant: grant, denial: .outsideContext)
            return MCPToolResult(text: "No clip with that id.", isError: true)
        case .sensitive:
            await record(.getClip, grant: grant, denial: .sensitive)
            return MCPToolResult(
                text: "Clip is sensitive and cannot be read over MCP.", isError: true)
        case .metadata(let item):
            // A metadata summary WAS returned to the agent, so it counts as one
            // result even though the content body is withheld by scope — this
            // keeps "Agent results returned" honest. The .scope denial still
            // records that the body itself was never exposed.
            await record(.getClip, grant: grant, count: 1, denial: .scope)
            return ok(
                ClipDetail(
                    summary: ClipSummary(item: item, in: grant.contextPack), content: nil,
                    contentWithheld: true))
        case .content(let item, let content):
            await record(.getClip, grant: grant, count: 1)
            // The payload row came from the authorized snapshot, but blob bytes
            // are read after it closes. A blob reclaimed in between yields no
            // body; report it as withheld rather than as an empty clip.
            let body = contentText(content)
            return ok(
                ClipDetail(
                    summary: ClipSummary(item: item), content: body,
                    contentWithheld: body == nil))
        case .reviewed(let item, let text, let image):
            await record(.getClip, grant: grant, count: 1)
            return reviewedDetail(item, text: text, image: image, in: grant.contextPack)
        }
    }

    private func createPin(
        _ args: CreatePinArgs,
        grant: MCPClientGrant
    ) async throws -> MCPToolResult {
        guard let id = UUID(uuidString: args.id) else {
            await record(.createPin, grant: grant)
            return MCPToolResult(text: "No clip with that id.", isError: true)
        }
        // Visibility, context membership and sensitivity come from one store
        // snapshot, like getClip. Pinning never needs the body, so the check
        // runs with metadata scope and never selects payload columns.
        var policyGrant = grant
        policyGrant.scope = .metadata
        switch try await readForMCP(id: id, grant: policyGrant) {
        case .missing:
            await record(.createPin, grant: grant)
            return MCPToolResult(text: "No clip with that id.", isError: true)
        case .outsideContext:
            // Generic miss message — see getClip: don't let the reply reveal
            // that an out-of-context id exists elsewhere in the store.
            await record(.createPin, grant: grant, denial: .outsideContext)
            return MCPToolResult(text: "No clip with that id.", isError: true)
        case .sensitive:
            await record(.createPin, grant: grant, denial: .sensitive)
            return MCPToolResult(text: "Sensitive clips cannot be pinned over MCP.", isError: true)
        case .metadata, .content, .reviewed:
            break
        }

        if !requiresContextPack {
            var boardName: String?
            if let requested = args.board?.trimmingCharacters(in: .whitespacesAndNewlines),
                !requested.isEmpty
            {
                let board = try await board(named: requested)
                try await store.assign(clipID: id, toBoard: board.id)
                boardName = board.name
            }
            try await store.setPinned(id: id, true)
            await record(.createPin, grant: grant)
            return ok(CreatePinResult(id: args.id, pinned: true, board: boardName))
        }

        // A client grant approves organization inside a fixed context, not
        // arbitrary board creation. A requested board must be the selected
        // context board; curated packs may only pin.
        let requestedBoard = args.board?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let requestedBoard, !requestedBoard.isEmpty {
            // Only a board-scoped pack authorizes organizing into that board. A
            // curated (clip-ids) pack may carry a display name but has no
            // boardID — it may only pin, never target a board.
            guard let pack = grant.contextPack, pack.boardID != nil,
                let selectedName = pack.boardName,
                requestedBoard.caseInsensitiveCompare(selectedName) == .orderedSame
            else {
                await record(.createPin, grant: grant, denial: .outsideContext)
                return MCPToolResult(
                    text: "This client cannot organize outside its approved context pack.",
                    isError: true)
            }
        }

        try await store.setPinned(id: id, true)
        await record(.createPin, grant: grant)
        // Report a board only for a genuine board pack, so a curated pack that
        // merely carries a name never claims an assignment that never happened.
        let reportedBoard = grant.contextPack?.boardID != nil ? grant.contextPack?.boardName : nil
        return ok(CreatePinResult(id: args.id, pinned: true, board: reportedBoard))
    }

    private func pasteStack(
        _ args: PasteStackArgs,
        grant: MCPClientGrant
    ) async throws -> MCPToolResult {
        guard args.ids.count <= Self.maximumPasteStackClips else {
            await record(.pasteStack, grant: grant, denial: .invalidArguments)
            return MCPToolResult(
                text: "paste_stack accepts at most \(Self.maximumPasteStackClips) clip ids.",
                isError: true)
        }
        if grant.scope == .metadata {
            await record(.pasteStack, grant: grant, denial: .scope)
            return MCPToolResult(
                text: "paste_stack needs content access approved in Gancho Settings.",
                isError: true)
        }
        var clips: [StackClip] = []
        for raw in args.ids {
            guard let id = UUID(uuidString: raw) else { continue }
            switch try await readForMCP(id: id, grant: grant) {
            case .content(let item, let content):
                guard let body = contentText(content) else { continue }
                clips.append(StackClip(id: raw, title: item.title, text: body))
            case .reviewed(_, let text?, _):
                clips.append(
                    StackClip(id: raw, title: nil, text: text, representation: .recognizedText))
            case .reviewed(_, nil, _):
                continue
            case .missing, .outsideContext, .sensitive, .metadata:
                continue
            }
        }
        await record(.pasteStack, grant: grant, count: clips.count)
        return ok(
            PasteStackResult(
                clips: clips,
                combinedText: try TextComposition.join(clips.map(\.text), separator: "\n\n"),
                count: clips.count))
    }

    private func listBoards(grant: MCPClientGrant) async throws -> MCPToolResult {
        let allBoards = try await store.pinboards()
        let boards: [Pinboard]
        if let selectedID = grant.contextPack?.boardID {
            boards = allBoards.filter { $0.id == selectedID }
        } else if !requiresContextPack {
            boards = allBoards
        } else {
            // A curated clip set does not authorize ambient board metadata.
            boards = []
        }
        await record(.listBoards, grant: grant, count: boards.count)
        return ok(ListBoardsResult(boards: boards.map(BoardSummary.init), count: boards.count))
    }

    // MARK: - Context and exposure

    /// A reviewed selection authorizes revisions, not just ids. Narrow before
    /// LIMIT so a changed clip cannot displace an unchanged match. Search hits
    /// are checked again above in case an edit races this preliminary read.
    private func searchableIDs(
        in pack: MCPContextPack, grant: MCPClientGrant
    ) async throws -> Set<UUID>? {
        let selectedIDs = pack.clipIDs.isEmpty ? nil : pack.clipIDs
        guard let revisions = pack.clipRevisions else { return selectedIDs }
        let ids = revisions.keys.compactMap(UUID.init(uuidString:)).filter {
            selectedIDs?.contains($0) ?? true
        }
        var searchable: Set<UUID> = []
        for item in try await store.items(ids: ids) where pack.isReviewedRevision(item) {
            if try await hasReviewedRepresentation(item.id, in: pack, grant: grant) {
                searchable.insert(item.id)
            }
        }
        return searchable
    }

    /// Recognized text changes without a new revision, so a search could match
    /// text nobody reviewed. The snapshot read compares it with the reviewed text.
    private func hasReviewedRepresentation(
        _ id: UUID, in pack: MCPContextPack, grant: MCPClientGrant
    ) async throws -> Bool {
        guard !pack.representations(of: id).isEmpty else { return true }
        var policyGrant = grant
        policyGrant.scope = .metadata
        guard case .metadata = try await readForMCP(id: id, grant: policyGrant) else {
            return false
        }
        return true
    }

    private func readForMCP(id: UUID, grant: MCPClientGrant) async throws -> MCPClipReadResult {
        try await store.readForMCP(
            id: id, grant: grant, requiresContextPack: requiresContextPack, now: now())
    }

    private func contentText(_ content: ClipContent?) -> String? {
        switch content {
        case .text(let text): return text
        case .fileReferences(let paths): return paths.joined(separator: "\n")
        case .binary(let data, let type):
            return "[binary content: \(type), \(ByteSize.formatted(data.count))]"
        case nil: return nil
        }
    }

    private func board(named name: String) async throws -> Pinboard {
        if let existing = try await store.pinboards().first(where: {
            $0.name.caseInsensitiveCompare(name) == .orderedSame
        }) {
            return existing
        }
        return try await store.createPinboard(name: name, sfSymbol: "square.stack")
    }

    // MARK: - Ledger

    private func record(
        _ tool: MCPToolName,
        grant: MCPClientGrant,
        count: Int = 0,
        denial: MCPAccessDenialReason? = nil
    ) async {
        await log(
            MCPAccessEvent(
                tool: tool,
                scope: grant.scope,
                accessMode: grant.accessMode,
                grantID: grant.id,
                clientName: grant.safeClientName,
                resultCount: count,
                wasDenied: denial != nil,
                denialReason: denial,
                context: grant.contextPack.map(MCPAccessContext.init),
                occurredAt: now()))
    }

    private func record(
        _ tool: MCPToolName,
        resolution: MCPGrantResolution,
        denial: MCPAccessDenialReason?
    ) async {
        if let grant = resolution.grant {
            await record(tool, grant: grant, denial: denial)
        } else {
            await log(
                MCPAccessEvent(
                    tool: tool,
                    scope: .metadata,
                    wasDenied: true,
                    denialReason: denial,
                    occurredAt: now()))
        }
    }

    private func denialMessage(for resolution: MCPGrantResolution) -> String {
        switch resolution {
        case .active:
            "Access denied."
        case .disabled:
            "Gancho MCP access is off. Enable it in Gancho Settings."
        case .missing:
            "This MCP client has no approved grant. Create one in Gancho Settings."
        case .invalidContext:
            "This MCP client grant has no explicit context. Create a new grant in Gancho Settings."
        case .expired:
            "This MCP client grant expired. Renew it in Gancho Settings."
        case .revoked:
            "This MCP client grant was revoked. Create a new grant in Gancho Settings."
        }
    }

    func ok(_ value: some Encodable) -> MCPToolResult {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let text =
            (try? encoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return MCPToolResult(text: text)
    }

    private static func mode(_ raw: String?) -> ClipSearchQuery.Mode {
        switch raw?.lowercased() {
        case "exact": return .exact
        case "regex": return .regex
        default: return .fuzzy
        }
    }

    static let maximumPasteStackClips = 100
}

extension MCPToolRunner {
    /// The JSON block describes what follows; an image block is added only for
    /// bytes that still match the reviewed derivative.
    func reviewedDetail(
        _ item: ClipItem, text: String?, image: Data?, in pack: MCPContextPack?
    ) -> MCPToolResult {
        let granted = pack?.reviewedImage(of: item.id)
        let detail = ClipDetail(
            summary: ClipSummary(reviewedOf: item), content: text,
            contentWithheld: text == nil,
            representation: text == nil ? nil : .recognizedText,
            image: granted.map {
                SharedImage(
                    mimeType: $0.mimeType, width: $0.width, height: $0.height,
                    withheld: image == nil)
            })
        let json = ok(detail)
        guard let granted, let image else { return json }
        return MCPToolResult(content: json.content + [.image(image, mimeType: granted.mimeType)])
    }

    /// Ordinary and reviewed clips that match. Mid-word matches only fill the room
    /// that word matches in both groups leave.
    func contextHits(
        _ query: ClipSearchQuery, among reviewed: Set<UUID>, in pack: MCPContextPack,
        grant: MCPClientGrant, limit: Int
    ) async throws -> [ClipItem] {
        var hits: [ClipItem] = []
        for matching in [ClipSearchQuery.WordMatching.starts, .inside] where hits.count < limit {
            var query = query
            query.wordMatching = matching
            var found = try await store.search(query, limit: limit)
            found += try await reviewedHits(query, among: reviewed, in: pack, limit: limit)
            for item in found
            where pack.isReviewedRevision(item) && !ClipSafePresentation.requiresMasking(item)
                && (pack.clipIDs.isEmpty || pack.clipIDs.contains(item.id))
                && !hits.contains(where: { $0.id == item.id })
            {
                if try await hasReviewedRepresentation(item.id, in: pack, grant: grant) {
                    hits.append(item)
                }
            }
        }
        return Array(hits.prefix(limit))
    }

    /// Reviewed clips may match only on the text the user reviewed: never on
    /// their hidden title or preview, never on an image's unshared OCR text,
    /// and not at all under metadata scope. An empty query still lists them.
    /// Relevance scores of separate queries do not compare, so these follow.
    func reviewedHits(
        _ query: ClipSearchQuery, among ids: Set<UUID>, in pack: MCPContextPack, limit: Int
    ) async throws -> [ClipItem] {
        let hasText = !query.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let matchable = hasText ? ids.filter { pack.sharesRecognizedText(of: $0) } : ids
        guard !matchable.isEmpty else { return [] }
        var scoped = query
        scoped.includedIDs = matchable
        scoped.bodyOnly = true
        return try await store.search(scoped, limit: limit)
    }
}
