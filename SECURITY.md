# Security Policy

## Reporting a Vulnerability

If you discover a security vulnerability in this repository, please report it privately using [GitHub's built-in reporting tool](https://github.com/CommandLineCoding/Elephant/security/advisories). Please do not open a public issue. We appreciate responsible disclosure and will acknowledge your report as soon as possible.

## Scope

Reports are especially welcome for:

- The Go server (`server/`): authentication, JWT/refresh-token handling, OAuth, group authorization and the WebSocket hub
- The E2EE implementation: prekey distribution (`/api/e2ee/*`) and the client's Signal Protocol usage (`mobile/lib/services/signal_service.dart`)
- Local data protection in the mobile app (SQLCipher database and secure storage)

Known limitations: group messages are end-to-end encrypted only once every member's app supports it, and until a server turns on `GROUP_E2EE_REQUIRED` it still accepts plaintext group messages from older apps. Messages sent before a group was encrypted stay readable to the server. The member list is what the server says it is, so a malicious server could add itself to a group (signed membership is planned). See [docs/GROUP_E2EE.md](docs/GROUP_E2EE.md).

Thank you for helping to keep Elephant secure!
