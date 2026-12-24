# Security Policy

**Owner & Developer:** Jadav Himanshu (RyuBreed Academia)

## Supported Versions

Only the latest production release of **RyuBreed Academia** receives security updates and patches.

| Version | Supported |
| ------- | --------- |
| 1.x (latest) | :white_check_mark: |
| < 1.0 | :x: |

## Reporting a Vulnerability

**Please do not report security vulnerabilities through public GitHub issues.**

If you discover a security vulnerability in the RyuBreed Academia app, backend, or related services, please report it privately to the owner & developer:

- **Owner & Developer:** Jadav Himanshu
- **Email:** `ryubreed@gmail.com`
- **Subject:** `[SECURITY] Brief summary of the issue`

Please include:
1. A clear description of the vulnerability and its potential impact.
2. Steps to reproduce the issue (or proof of concept).
3. Affected app version, platform (Android/Web), or endpoint.

### Response Timeline
- We aim to acknowledge receipt within **48 hours**.
- Confirmed vulnerabilities will be investigated, prioritized, and patched as quickly as possible.
- Please allow reasonable time for remediation before disclosing details publicly.

## Security Practices

- Release signing keys (`key.properties`, `*.jks`, `*.keystore`), API secrets, and database backups are excluded from version control.
- Cloud Firestore access is enforced through strict server-verified security rules.
- Subscription licenses are cryptographically signed and verified server-side.
