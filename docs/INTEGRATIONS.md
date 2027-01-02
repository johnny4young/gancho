# Gancho integrations — CLI, MCP server, VS Code

Gancho exposes the clipboard history to the terminal, to local AI agents, and
to the editor — all **local, offline, no account, no network**. Every
integration opens the same on-device store the app uses
(`~/Library/Application Support/Gancho/`, or `Gancho-Debug/` for a Debug build); the macOS app is unsandboxed, so a
Homebrew-installed binary reaches the exact same database (GRDB in WAL mode →
safe concurrent access, app open or closed).

Local transport does not constrain an authorized client's later behavior. A
client can send received content to its own model/provider; grant only the
smallest context you intend to share. Revocation blocks subsequent reads, not
copies the client already received.

> The MCP server **never** exposes sensitive clips (passwords, keys, cards the
> detector flagged), in any scope. The CLI leaves them out too, unless you ask
> with `--include-sensitive` or `--reveal`.

---

## The `gancho` CLI

A single executable (`Packages/GanchoKit` → product `gancho`). Build it with:

```bash
swift build -c release --package-path Packages/GanchoKit --product gancho
# → Packages/GanchoKit/.build/release/gancho
```

| Command | What it does |
| --- | --- |
| `gancho search <query> [--limit N] [--mode exact\|fuzzy\|regex] [--include-sensitive] [--json]` | Search history; prints `id⇥kind⇥title` (or JSON with `--json`). `--include-sensitive` also lists sensitive clips, masked. |
| `gancho copy <clip-id> [--reveal] [--local-only]` | Put a clip's content back on the system pasteboard. Sensitive clips need `--reveal`. They, and any clip whose text reads as a secret, are marked concealed, transient, and local-only (off Universal Clipboard), and the command says so. That includes a clip marked “Not a secret” in the app. Pass `--local-only` to keep ordinary clips on this Mac too. Expired clips are refused. |
| `gancho save [--title <t>] [--language <id>] [--content-base64 <b64>] [--allow-secret]` | Save a snippet into the Library (or pipe raw text on stdin). Detected secrets are refused unless `--allow-secret` is passed. With `--language`, [Literal text](SNIPPETS.md#literal-text-mode) starts on unless the text uses `{clipboard}`, `{date}` or `{cursor}`; without it, `{name}` is a field to fill. |
| `gancho export [--csv] [--include-sensitive] [--out <path>]` | Export history as JSON (default) or CSV, without sensitive clips; `--include-sensitive` adds them, content unmasked. `--out` files are owner-only. Gancho's CSV can be imported back. |
| `gancho boards [--json]` | List board identifiers used to create explicit MCP contexts. |
| `gancho pin <clip-id>` / `gancho unpin <clip-id>` | Organize one clip from the terminal. |
| `gancho mcp --grant <grant-id>` | Run one authorized stdio MCP session (see below). |
| `gancho status` | Print the store path, clip count, and MCP state. |
| `gancho enable` / `gancho disable` | Toggle the MCP server globally; enabling it does not authorize a client. |
| `gancho grant --client <name> --board <id> ...` | Create an expiring client grant with explicit board/time context. |
| `gancho connect --client <id> --board <id> ...` | Create the grant and set up the client with it. |
| `gancho revoke <grant-id>` | Revoke a client; its next call fails closed without a restart. |
| `gancho completions <zsh\|bash\|fish>` | Print a [completion script](#shell-completions) for the shell. |

The store directory defaults to the app's; override it with the
`GANCHO_STORE_DIR` environment variable (useful for tests or alternate
profiles). `search`/`copy`/`save`/`export` are your own actions and are **not**
logged; only the MCP server logs (it serves automated agents).

### Shell completions

From the first release after 0.16.0, the Homebrew cask installs completions for
`zsh`, `bash` and `fish`, where
[your shell loads Homebrew's](https://docs.brew.sh/Shell-Completion). For any
other install, add the line for your shell to its startup file:

```bash
source <(gancho completions zsh)      # zsh, after compinit
eval "$(gancho completions bash)"     # bash, including the 3.2 that macOS ships
gancho completions fish | source      # fish
```

The scripts complete commands, flags and fixed values. They never run `gancho`,
so they never read your history.

---

## Local MCP server (`gancho mcp`)

A stdio JSON-RPC server that lets approved local AI agents (Claude, Cursor)
work inside an explicit Gancho context. **Opt-in and OFF by default** — enable
it in **Settings → Integrations** or with `gancho enable`. Enabling the server
does not authorize a process: every MCP launch also needs one live client grant.
State lives in an owner-only config file in the store directory, so the app and
CLI share revocation and expiry without entitlements.

**Tools:** `search_clips`, `get_clip`, `create_pin`, `paste_stack`,
`list_boards`. Read-only grants do not advertise `create_pin`.

Every grant combines four independent limits:

- **Client identity and lifetime.** A bounded display name plus an expiry date;
  revoke takes effect when an already-running server resolves its next call.
- **Explicit context.** One approved board (or a curated clip set in embedded
  clients), optionally narrowed to the last hour/day/week/month. There is no
  ambient-history fallback.
- **Read policy.** `metadata` returns titles/previews only and its search matches
  only titles and previews (no regex); `boards` can return
  content for marked clips inside the context; `all` can return non-sensitive
  content, still only inside the context.
- **Mutation policy.** Read-only is the default. Read-write permits pinning or
  organizing only inside the approved context, never arbitrary board creation.

Sensitive clips are excluded under every policy. Database queries apply context
filters before results leave the store, and out-of-context IDs look identical
to missing IDs. Every call is recorded to a **content-free** access ledger
(grant/client, tool, policy, result count, denial reason, timestamp — never
clip content), shown in **Privacy Center → Agent access**. Each row
also keeps the grant's board, curated-selection size and time window as they
were when the call ran, so editing a grant never rewrites older rows.

### Seeing reads as they happen

After each logged call, `gancho mcp` posts a distributed notification that
carries only its name. Gancho then reads the new ledger rows itself: a read
that returned clips, or a pin, lights a blue dot on the menu-bar icon for two
minutes (or until you open the menu) and shows a HUD with the client, the
count, the grant's board and window, and **Revoke**. One client's calls within
five seconds add up in a single HUD; denials stay in the ledger. Boards an
active grant exposes are marked **Exposed to agents** in the Library. Turn the
dot and HUD off in **Settings → Integrations**.

### Connecting a client

In **Settings → Integrations → MCP Access**, click **Add client…**, choose the
client and a board, and click **Connect**. The sheet shows what will be added to
the client's configuration file. Or do the same from the CLI:

```bash
gancho boards --json
gancho connect --client claude-desktop --board <board-id>
```

- Clients: `claude-desktop`, `cursor`, `gemini-cli`, `vscode` and `windsurf` get
  an entry in their own file. For `claude-code` and `codex`, Gancho gives you
  their own `mcp add` command instead. Codex shares its setup with the
  ChatGPT desktop app and its IDE extension. Its command replaces any Gancho
  settings you have in Codex; to keep them, change only the `--grant` value in
  `config.toml`.
- `vscode` writes `~/.copilot/mcp-config.json`. VS Code's Copilot agent and
  GitHub Copilot CLI both read that file, so the grant gives access to both. The
  older Local agent in VS Code reads `mcp.json` and isn't set up.
- `gancho connect` follows `GEMINI_CLI_HOME` and `COPILOT_HOME`. The app can't see
  a variable that only your shell sets; it shows the file before it writes.
- Without options the grant is metadata only, read only, for the last week, and
  expires in 7 days. `--scope`, `--time`, `--write` and `--expires-hours` change that.
- Only the `gancho` entry changes. The previous file stays next to the new one,
  with `gancho-backup` in its name, and only you can read it. It may contain
  credentials from other MCP servers. Each time you connect, Gancho keeps the
  newest backup and deletes the older ones it made of that file. An older one
  stays if Gancho can't read it, or if it has a server or a setting that neither
  the file nor a newer backup has.
- If the client saves its file while Gancho is connecting, Gancho stops. A save in
  the last instant before Gancho replaces the file can still be lost.
- A file Gancho can't parse is left alone, including one with comments. Use
  `--print` and paste the entry.
- `--print` creates the grant and prints the entry without writing any file.
- Connecting again with other access revokes the grant that entry used before.
  With `--print`, Claude Code or Codex, revoke the earlier grant yourself.
- If local agent access was off, connecting turns it on, and other valid grants
  work again.

An expired board grant shows **Renew**, which keeps the same id, so the client's
configuration still works.

For any other client, choose **Other** in the app or create the grant yourself:

```bash
gancho grant --client "Claude Code" --board <board-id> \
  --scope metadata --time last-week --expires-hours 24
# Copy the printed command: gancho mcp --grant <grant-id>
```

The examples below use the printed grant ID. Do not reuse one grant across
clients; separate identities make expiry, revocation, and the access ledger
meaningful.

**Claude Code (CLI):**

```bash
claude mcp add gancho -- /absolute/path/to/gancho mcp --grant <grant-id>
```

**Claude Desktop** — `~/Library/Application Support/Claude/claude_desktop_config.json`:

```json
{ "mcpServers": { "gancho": { "command": "/absolute/path/to/gancho", "args": ["mcp", "--grant", "<grant-id>"] } } }
```

**Cursor** — `~/.cursor/mcp.json`: same shape as Claude Desktop.

Use `gancho status` to inspect grant state and `gancho revoke <grant-id>` to
stop a client. Disabling MCP remains a global emergency stop.

### Selected context

Selected text clips can be reviewed and copied as bounded Markdown, with an
optional read-only grant limited to exactly those clips that expires after one
hour. A clip that changes after the grant (an edit, a title or a pin) stops
being served until you grant it again. Archived and expired clips are treated
as missing by every MCP read. See [docs/SELECTED-CONTEXT.md](SELECTED-CONTEXT.md).

---

## VS Code extension

At `integrations/vscode/` (TypeScript; not an Xcode target). Adds the
**“Gancho: Save Selection”** command: it takes the current selection (or the
whole document) plus its `languageId` and pipes it to `gancho save` on stdin,
so the text never shows in the process list. If the CLI isn't on `PATH`, it offers a **Download Gancho** link
instead of failing. The language is always sent, so
[Literal text](SNIPPETS.md#literal-text-mode) starts on; turn it off in the
Library to fill `{fields}`.

```bash
cd integrations/vscode
npm install
npm run compile        # tsc → out/extension.js
```

Press <kbd>F5</kbd> for an Extension Development Host, or package a `.vsix` with
`npx @vscode/vsce package`. The `gancho.path` setting overrides the binary
location.

---

## Distribution status

- **Homebrew cask — published.** The public tap installs the signed Mac app and
  exposes its bundled CLI and MCP server on `PATH`:

  ```bash
  brew tap johnny4young/tap
  brew install --cask gancho
  ```

  `scripts/homebrew/gancho.rb` remains an optional source-only CLI formula
  template. Publishing that separate formula is owner-gated and is not needed
  to use the CLI included with the cask.
- **VS Code Marketplace — not published.** The extension already uses the
  `johnny4young` publisher identifier and builds locally. Marketplace account
  access, final package inspection, and `npx @vscode/vsce publish` remain
  owner-gated.
- **Website — published.** The canonical download and product site is
  [gancho.app](https://gancho.app).
