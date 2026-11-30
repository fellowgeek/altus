# Security regression checks

Run the PHP checks from the project root with PHP 8.4 or newer and the server’s Composer dependencies installed in `public/vendor/`. The separate Nginx check requires Python 3 and a running local test server.

```bash
php private/security/auth.php
php private/security/deletion.php
php private/security/stream.php
php private/security/session.php
python3 private/security/nginx.py
```

The PHP tests create temporary SQLite databases, files, sessions, and local HTTP
servers. They never load deployment settings or use the real account database or
storage. The Nginx check makes anonymous, read-only requests to the local Docker
server; pass `--base-url` to check a different authorized test instance.

Coverage includes password-bound MFA challenges, shared attempt limits, symlink
deletion boundaries, active-document downloads, native PDF response policies and
signature validation, media byte ranges (including suffix ranges), origin and CSRF
checks, HTTP verb enforcement, session rotation/logout, and cookie and stateless
API authentication. The PHP test HTTP router is available only with an explicit
test environment flag and is outside the public document root.

For the cookie and CSRF handshake, see [cloud API sign-in](../../docs/development.md#sign-in-and-make-a-request). For tests that exercise a complete Ubuntu installation, see [server tests](../../docs/development.md#server-tests).
