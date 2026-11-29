# Altus for Mac

Altus runs in the menu bar and keeps a Finder folder synchronized with one Altus account. Open the standalone `AltusMac.xcodeproj` in Xcode. The deployment target is macOS 13 or later.

## Connect

Deploy the matching PHP server changes and use an HTTPS address trusted by macOS. In Altus Settings, sign in with your username and password, complete TOTP if prompted, and choose an empty folder. The initial download includes empty directories and resumes completed files after a restart. The download limit defaults to two and can be set from one to eight.

Two-way mode propagates additions, changes, moves, and deletions in either direction. Concurrent edits retain the cloud version at the original path and upload a named local conflict copy. Receive-only mode restores the cloud version and places divergent local content in **Open Recovered Files**, accessible from the gear menu. The app ignores hidden files and common system metadata. It supports regular files and directories. File sizes are subject to the server's upload limits.

The menu includes progress, pause/resume, Sync Now, and Settings. The gear rotates during transfers when Reduce Motion is off. Enable **Launch at login** in Settings after placing Altus in Applications.

## Authentication and sync

Interactive login explicitly requests the existing ohCRUD account token. For accounts with TOTP, the server returns the token only after verifying the code. The Mac stores this token in the login keychain. Passwords and TOTP codes are transient. At launch or after session expiry, the Mac sends the token in the HTTPS `Token` header to `POST /api/v1/auth/login`. Normal transfers use the resulting in-memory session cookie and CSRF token. An unavailable network or locked keychain can delay reconnection. Account token rotation prevents future renewals using the old token. Disconnect removes the local credential and ends the current session when the server is reachable. The ohCRUD token is account-wide.

The SQLite server initializes its change journal on the first authenticated desktop inventory request. The Mac reads changes in pages of 512 and polls every 30 seconds. Finder events, wake, and periodic rescans trigger local reconciliation. App writes carry the inventory cursor and library identity. A stale cursor triggers reconciliation before another attempt. Conditional downloads verify the item revision and length before installation. A directory must be empty on the server before the Mac can delete it.

Web and mobile mutations appear in the journal automatically. For changes made directly to the server's storage directory, run Altus Quick Sync or schedule it once on the server. For example, from the Docker Compose project directory:

```sh
docker compose exec -T --user www-data php php /app/index.php "/api/v1/sync/"
```

Quick Sync detects external content edits by file size and modification time. External tools that preserve both can require an explicit timestamp update before indexing.

## Build and verify

From the repository root, build the universal ad-hoc release:

```sh
xcodebuild -project clients/macos/AltusMac.xcodeproj -scheme AltusMac \
  -configuration Release -derivedDataPath clients/macos/build \
  ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO build
codesign --verify --strict --deep clients/macos/build/Build/Products/Release/Altus.app
ditto -c -k --keepParent clients/macos/build/Build/Products/Release/Altus.app clients/macos/build/Altus-Mac.zip
```

The project defaults to ad-hoc signing. For a notarized public release, archive with the distributor's Developer ID Application identity and notarize the signed build.

Run `clients/macos/Tests/integration.sh` on a Mac with Xcode, PHP 8.4 or later, and the server's Composer dependencies installed. The suite runs a disposable loopback server, creates its own SQLite database and sync folders, and exercises Keychain with a fixture credential. It covers token renewal and rotation, paginated inventory, conditional updates, interrupted hydration, conflict recovery, both sync modes, moves, deletes, and saved folder identity.
