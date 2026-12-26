# Security Policy

Gancho handles clipboard data — treat every report seriously.

## Supported versions

Security fixes ship on the latest public release line. Users on older releases
should upgrade through Sparkle, Homebrew (`brew upgrade --cask gancho`), or
[GitHub Releases](https://github.com/johnny4young/gancho/releases/latest).

| Version | Security fixes |
| --- | --- |
| Latest public `0.x` (currently `0.15.x`) | Supported |
| Older `0.x` releases (including Intel `0.10.2`) | Not supported — upgrade to latest |

## Reporting a vulnerability

**Do not open public issues for vulnerabilities.** Use either private channel:

1. **GitHub Private Vulnerability Reporting (preferred):**
   [Report a vulnerability](https://github.com/johnny4young/gancho/security/advisories/new)
2. **Email:** `asesordeprogramacion@gmail.com` with details and reproduction steps.

You will receive an acknowledgment within **72 hours**.

## Scope of special interest

- Anything that could exfiltrate clipboard content or expose it in logs,
  telemetry, process arguments, or support bundles.
- Bypasses of the sensitive-type (`org.nspasteboard`) or excluded-app capture
  veto.
- Weaknesses in at-rest encryption (SQLCipher / sealed blobs / Share inbox),
  Keychain access scoping, or iCloud end-to-end encrypted fields.
- Local MCP server authorization, scope, revocation, or context-pack bypasses.

## Maintainer response process

See [docs/runbooks/vulnerability-report.md](docs/runbooks/vulnerability-report.md)
for the triage, remediation, disclosure, and emergency-release runbook.
