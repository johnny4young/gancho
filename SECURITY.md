# Security Policy

Gancho handles clipboard data — treat every report seriously.

**Do not open public issues for vulnerabilities.** Email
asesordeprogramacion@gmail.com with details and reproduction steps. You will get an
acknowledgment within 72 hours.

Scope of special interest:

- Anything that could exfiltrate clipboard content or expose it in logs,
  process arguments, or support bundles.
- Bypasses of the sensitive-type or excluded-app capture veto.
- Weaknesses in at-rest encryption (SQLCipher, sealed blobs, Share inbox),
  Keychain access scoping, or encrypted iCloud fields.
- Local MCP server authorization, scope, or revocation bypasses.

The maintainer handles reports with the
[vulnerability runbook](docs/runbooks/vulnerability-report.md).
