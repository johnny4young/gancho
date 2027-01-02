# Gancho documentation

Start with the [project README](../README.md) to build and run the app. The
pages here go deeper, one topic each.

## How Gancho is built

| Page | What it answers |
| --- | --- |
| [Architecture](ARCHITECTURE.md) | The modules, what each may import, and the invariants that hold across them |
| [Threat model and data flow](SECURITY-MODEL.md) | What Gancho protects, from whom, and which test proves each mitigation |
| [Product truth contract](PRODUCT-TRUTH.md) | What the app may claim in public, and the gate that checks it |
| [Deployment floor](DEPLOYMENT-FLOOR.md) | The minimum OS and how newer APIs are gated |
| [Dependencies](DEPENDENCIES.md) | Every pinned dependency, why it is pinned, and how to update one |

## Features

| Page | What it answers |
| --- | --- |
| [Integrations](INTEGRATIONS.md) | The CLI, the MCP server and the VS Code extension |
| [Selected context for AI](SELECTED-CONTEXT.md) | How reviewed clips are shared with an agent |
| [Text recipes](TEXT-RECIPES.md) | Deterministic transforms and how they are stored |
| [Scoped hybrid retrieval](HYBRID-RETRIEVAL.md) | How keyword and meaning search combine |
| [Multimodal retrieval evaluation](MULTIMODAL-EVALUATION.md) | How image search quality is measured |
| [On-device translation](TRANSLATION.md) | Which engine translates, and when none can |
| [Copy text from the screen](SCREEN-OCR.md) | The on-demand screen OCR flow |
| [Keyboard shortcuts and gestures](SHORTCUTS.md) | Every shipped macOS and iPadOS shortcut, plus shelf gestures |
| [Snippet draft recovery](SNIPPETS.md) | What happens to an unsaved snippet edit |

## Storage and sync internals

| Page | What it answers |
| --- | --- |
| [Store recovery](STORE-RECOVERY.md) | Which process owns the store and how a damaged one is recovered |
| [Portable archive publication](ARCHIVE-PUBLICATION.md) | How a backup is written so a failed export leaves nothing half-done |
| [Pending board deletions](BOARD-DELETION-SYNC.md) | How a local board deletion meets a remote change |
| [Content-bound embeddings](CONTENT-BOUND-EMBEDDINGS.md) | Why a background embedding never lands on edited content |
| [Content-bound titles](CONTENT-BOUND-TITLES.md) | Why a generated title never lands on edited content |

## Working on the project

| Page | What it answers |
| --- | --- |
| [Contributing](../CONTRIBUTING.md) | Branches, commits, checks and review |
| [Accessibility](ACCESSIBILITY.md) | What is verified, and where |
| [Localization](LOCALIZATION.md) | How strings are added in English and Spanish |
| [Entitlement verification](ENTITLEMENT-VERIFICATION.md) | Checking entitlement-dependent behavior without a device |
| [Search outcome testing](testing/search-outcomes.md) | The local search-quality fixtures |
| [Releasing](RELEASING.md) | The release runbook |
| [Vulnerability response runbook](runbooks/vulnerability-report.md) | How security reports are triaged, fixed, reported and disclosed |
| [Release notes](releases/) and [announcements](release-announcements.md) | What shipped, per version |
