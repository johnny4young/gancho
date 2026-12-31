# Keyboard shortcuts and gestures

Every shipped shortcut and shelf gesture on macOS and iPadOS, grouped by workflow.
Press `⌘/` inside the macOS panel — or choose **Keyboard shortcuts** from the
Help menu or status-item menu — to open the live cheat sheet with your configured
global bindings.

No clipboard content is shown or logged by the cheat sheet.

## macOS global shortcuts

Configure these in **Settings › Shortcuts** (`Apps/GanchoMac/GlobalShortcuts.swift`).
Unassigned shortcuts appear as **Not set** in `⌘/`.

| Action | Default | Notes |
| --- | --- | --- |
| Open panel | `⇧⌘V` | Toggles the clipboard panel from anywhere |
| Copy text from screen | `⌃⌥T` | Starts on-demand screen-region OCR; `esc` cancels |
| Private mode | Not set | Toggles Private Mode pause |
| Quick Paste | Not set | Opens the cursor-anchored mini-list (up to 9 recent clips) |
| Cyclic paste | Not set | Each press pastes the next history item |
| Paste from stack | Not set | Pops and pastes the front of the paste stack |
| Skip in stack | Not set | Advances past the current stack item without pasting |
| Back in stack | Not set | Steps back to the previous item in the active stack run |
| Paste with last transform | Not set | Runs the last delivered transform pipeline on the clipboard and pastes it |

Saved text recipes can also be given optional per-recipe global shortcuts in
Settings (no defaults).

## macOS main panel

### Recall

| Shortcut | Action |
| --- | --- |
| `↑` / `↓` | Move selection |
| `⇧↑` / `⇧↓` | Extend selection |
| `⌘`-click | Select multiple clips |
| `⌘↑` | Recall recent searches |
| `⌘↓` | Recall newer search |
| `⇧⌘F` | Cycle type filter |
| `⇧⌘M` | Cycle search mode |
| `⇥` | Complete a filter token |
| `Space` | Toggle focused rail chip (while a rail chip is focused) |
| `⌘A` | Select all in search |
| `⌘G` | Toggle list or gallery layout |
| `⌘D` | Toggle compact or standard list density |
| `⌘+` / `⌘-` | Resize panel text |
| `⌘0` | Reset panel text size |
| `⌘J` | Show clips copied around the selected item (context view) |

### Paste & stack

| Shortcut | Action |
| --- | --- |
| `↩` | Paste selected clip (or paste next item while the paste stack is shown) |
| `⌥↩` | Paste without formatting |
| `⌘V` | Paste selected clip (overrides native paste into search) |
| `⌥⌘V` | Paste selected clip without formatting |
| `⌘1`–`⌘9` | Paste that numbered clip |
| `⌥⌘↩` | Add selected clip(s) to the paste stack |
| `⌘Z` | Undo last action while an undo toast is visible (text-field undo wins when editing) |

The paste stack also supports configurable global shortcuts (`Paste from stack`,
`Skip in stack`, `Back in stack`) listed under [macOS global shortcuts](#macos-global-shortcuts).

### Peek & transforms

| Shortcut | Action |
| --- | --- |
| `→` | Open actions in the peek pane |
| `←` | Back to list |
| `⌘K` | All actions |
| `⌘T` | All actions (alias for `⌘K`) |
| `⌘Y` | Toggle full-content preview sheet (disabled while previews are hidden) |
| `⌘O` | Pop out detached peek window |
| `⇧⌘O` | Open link in browser (URL clips when previews are visible) |
| `⇧⌘R` | Reveal file in Finder (file clips when previews are visible) |
| `I` | Toggle eyedropper color picker (in peek, when color picking is available) |
| `⌫` | Delete selected clip (while focused in peek actions) |
| `esc` | Dismiss eyedropper, active transform, cheat sheet, paste stack, context, search, filters, or hide panel |

### Library & boards

| Shortcut | Action |
| --- | --- |
| `⌘P` | Pin or unpin |
| `⌘S` | Save as snippet |
| `⇧⌘S` | Save current search as a filter |
| `⌘B` | Add selection to board |
| `⇧⌘B` | Add selection to last board |

### OCR, privacy & help

| Shortcut | Action |
| --- | --- |
| `⇧⌘C` | Copy text from selected image |
| `⌘R` | Reveal a detected secret for 10 s (or hide it again) |
| `⌘,` | Settings |
| `⌘/` | Show or close this keyboard cheat sheet |

## macOS detached peek window

| Shortcut | Action |
| --- | --- |
| `⌘W` | Close detached peek |
| `⌘,` | Settings |
| `⌘K` / `⌘T` | All actions |
| `⌘V` | Paste clip |
| `⌥⌘V` | Paste clip without formatting |
| `⌘P` | Pin or unpin |
| `⌘B` / `⇧⌘B` | Add to board / last board |
| `⇧⌘C` | Copy text from image |
| `⇧⌘O` | Open link in browser (when previews are visible) |
| `⇧⌘R` | Reveal file in Finder (when previews are visible) |
| `⌘Z` | Undo last action while an undo toast is visible |

## macOS Quick Paste mini-list

| Shortcut | Action |
| --- | --- |
| `↑` / `↓` | Move selection |
| `↩` | Paste selected clip |
| `⌥↩` | Paste selected clip without formatting |
| `1`–`9` | Paste numbered clip |
| `⌥1`–`⌥9` | Paste numbered clip without formatting |
| `esc` | Dismiss Quick Paste |

## macOS Library window

| Shortcut | Action |
| --- | --- |
| `⌘F` | Focus Library search |
| `↑` / `↓` | Walk sidebar sections, boards, saved filters, and snippets |
| `⌘S` | Save snippet (in the snippet editor) |
| `⌘Z` | Undo last action while an undo toast is visible |

## macOS status-item menu & clicks

| Shortcut / gesture | Action |
| --- | --- |
| `⌘1`–`⌘5` | Paste recent clip (while menu is open) |
| `⌥⌘1`–`⌥⌘5` | Paste recent clip without formatting (while menu is open) |
| `⌘,` | Settings |
| `⌘Q` | Quit Gancho |
| `⌥`-click status icon | Pause or resume capture without opening the menu |
| `⌥⇧`-click status icon | Ignore the next clipboard copy without opening the menu |

The menu also lists **Keyboard shortcuts**, **Open panel**, **Library**, **Copy text from screen**, and the paste stack row when items are waiting.

## macOS Notch shelf gesture

Drag a clip or payload to the notch area (or top center on displays without a
notch while dragging) to open the shelf and drop it onto a target board. The
Notch shelf is drag-and-drop only and has no keyboard shortcut.

## iPadOS hardware keyboard

From `Apps/GanchoiOS/IPadSplitView.swift`:

| Shortcut | Action |
| --- | --- |
| `⌘F` | Focus search |
| `⌘↩` | Copy selected clip |
| `⌘1`–`⌘9` | Copy numbered clip in the visible history |
