# Security Policy

Gancho handles clipboard data — treat every report seriously.

## Supported versions

| Version / platform | Status | Security support duration |
| --- | --- | --- |
| Latest public `0.x` macOS release line (currently `0.16.x`, macOS 15.0+ Apple Silicon) | **Supported (rolling)** | Receives security fixes as patch releases until superseded by the next `0.x` minor release. Gancho will publish at least **90 days' advance notice** here and on `gancho.app` before discontinuing `0.x` security support. |
| Older `0.x` releases (including universal Intel `v0.10.2`) | **Not supported** | No further security fixes. Apple Silicon Macs should upgrade to the latest release; Intel Macs remain pinned to `v0.10.2` (see [`docs/DEPLOYMENT-FLOOR.md`](docs/DEPLOYMENT-FLOOR.md)). |
| iOS / iPadOS 26+ | **In preparation** | Not yet publicly released; security support starts at the first public App Store release. |

*Note: the rolling `0.x` duration, 90-day notice period, and free security-fix
terms below are pending final maintainer sign-off and will be re-evaluated before
`1.0`.*

### Security updates after the included year of Pro updates

Direct-download Pro includes a perpetual license plus 1 year of updates (see
[`docs/PRODUCT-TRUTH.md`](docs/PRODUCT-TRUTH.md)). **Security fixes on the
currently supported release line remain free on supported hardware and OS
versions** (macOS 15.0+ Apple Silicon) via Sparkle, Homebrew, and GitHub
Releases after that year. Today `0.x` ships from a single update feed with no
separate backport branch, so lapsed licenses can install the latest release; any
future update-gating introduced in `1.0+` must either exempt security releases
or offer a dedicated security-only feed.

## Reporting a vulnerability

**Do not open public issues for vulnerabilities.**

- **Email:** asesordeprogramacion@gmail.com with details, affected version,
  OS/architecture, and reproduction steps (use synthetic data — never send real
  clipboard content).
- **GitHub Private Vulnerability Reporting:** not enabled yet on this
  repository. Once the maintainer enables and verifies it, this section will
  list the private submission link.

You will receive an acknowledgment within **72 hours** of receipt.

## Scope of special interest

See [`docs/SECURITY-MODEL.md`](docs/SECURITY-MODEL.md) for the full threat
model. Reports are especially valuable for anything that could:

- exfiltrate clipboard content (including via logs, process arguments, crash
  output, or support bundles);
- bypass `org.nspasteboard` sensitive-type markers, excluded-app capture
  vetoes, secret masking, or pre-model redaction;
- weaken SQLCipher, sealed-blob, Share-inbox, Keychain, or iCloud end-to-end
  encryption boundaries; or
- bypass local MCP client authorization, scope limits, expiry, or revocation.

## Maintainer response process

Internal triage, classification, EU CRA timeline notes, compromise containment,
private-fork remediation, and expedited release steps are documented in
[`docs/runbooks/vulnerability-report.md`](docs/runbooks/vulnerability-report.md).
