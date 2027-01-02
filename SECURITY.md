# Security Policy

Gancho handles clipboard data — treat every report seriously.

**Do not open public issues for vulnerabilities.** Email
asesordeprogramacion@gmail.com with details, the affected version, OS version and
hardware, and reproduction steps. Use synthetic data, never real clipboard
content. You will get an acknowledgment within 72 hours.

Scope of special interest: anything that could exfiltrate clipboard content,
bypass the sensitive-type capture veto, weaken at-rest/in-sync encryption, bypass
local MCP client authorization, execute code through Gancho, or tamper with its
releases or update feed. See the [threat model](docs/SECURITY-MODEL.md).

Reports are handled with the
[vulnerability response runbook](docs/runbooks/vulnerability-report.md).
