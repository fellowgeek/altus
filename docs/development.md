# Altus developer reference

The browser, Windows, Linux, Mac, and mobile clients share the cloud API under `/api/v1`. Run shell commands below from the checkout root. [System architecture](../ARCHITECTURE.md) · [Framework internals](DOCUMENTATION.md)

## Sign in and make a request

1. Fetch `GET /api/v1/auth/csrfToken`. Keep the session cookie and read `data.csrf_token` from the JSON response.
2. Send `POST /api/v1/auth/login` with JSON fields `username` and `password`, the cookie, and an `X-CSRF-Token` header. Keep the replacement cookie and token returned by authentication.
3. If `data.totp_required` is true, send the six-digit `code` to `POST /api/v1/auth/verify` in the same session. Keep the updated credentials. Use the current CSRF token for every cookie-authenticated mutation, including logout.
4. Request `GET /api/v1/folders?parent_id=0` and `GET /api/v1/files?folder_id=0` to list the library root. Read `data.folders` and `data.files` respectively.

JSON responses include `success`, `data`, and `errors`. Successful stream, thumbnail, download, and ZIP requests return binary bodies. Cloud operations require an account with permission level 2 or 1. [Authentication controller](../public/app/controllers/cCloudAuth.php) · [Working HTTP examples](../private/hurl/test_cloud_passes.hurl)

## Cloud endpoints

Paths in this table are relative to `/api/v1`. Replace `:id` with the numeric item ID.

| Method | Path | Purpose |
| --- | --- | --- |
| GET | `/auth/me` | Read the signed-in profile and two-factor status. |
| POST | `/auth/logout` | End the session. |
| POST | `/user/password` | Change the password using `current_password` and `new_password`. |
| POST | `/user/totp/setup`, `/user/totp/verify`, `/user/totp/disable` | Start enrollment, confirm a code, or disable two-factor sign-in with the account password. |
| GET | `/folders`, `/files` | List by `parent_id` or `folder_id`. Both accept `favorites=1` and `sort`. Use `/folders?all=1` for the whole folder tree. |
| GET | `/files/search?q=…`, `/files/storageUsage` | Search file and folder names across the library, or read storage usage. |
| POST | `/folders` | Create a directory with `name` and optional `parent_id` and `color`. |
| POST | `/files/upload` | Send multipart `file`, optional `folder_id`, and a collision policy in `conflict` (`keep_both`, `overwrite`, or `cancel`). |
| PUT | `/folders/:id`, `/files/:id` | Rename, move, or change an item’s favorite flag with `{"is_favorite":1}` or `{"is_favorite":0}`. Folders also accept a color. |
| DELETE | `/folders/:id`, `/files/:id` | Remove the item from storage. A folder deletion includes its contents. |
| GET | `/files/:id/stream`, `/files/:id/thumb`, `/files/:id/download` | Preview a file, request an image thumbnail, or download an attachment. |
| GET | `/stream/batchDownload?file_ids=1,2` | Download selected files in a ZIP archive. |
| POST | `/sync` | Reconcile host-side storage changes with the file index. |
| GET | `/desktop/` | Read a page of journal entries using `after` and optional `until`, or use `revision_only=1` to check for changes. |

The [route table](../public/routes.php) maps these paths to their controllers. See [desktop synchronization](../ARCHITECTURE.md#desktop-sync) for cursor checks and session renewal.

## Server tests

Install Docker and [Hurl](https://hurl.dev/) on your development
machine, start Docker, and run from the checkout root:

```bash
private/hurl/test.sh
```

The runner creates a disposable Ubuntu 26.04 / PHP 8.5 / Nginx server, initializes
all tables through the native installer, and supplies generated account passwords
to Hurl through a private temporary variables file. It runs all four suites twice
against the same database to verify repeatability, then checks that uploaded files,
active file/folder records, and the published test page have been cleaned up after
each pass. It requires network access for Ubuntu packages and Composer; setup
may take several minutes.

The temporary HTTPS listener uses an automatically assigned localhost port and a
self-signed certificate. Certificate verification is disabled only for this test
instance. The checkout is mounted read-only; code is copied into the container.
Your settings, database, storage, running Docker stack, and host services are
untouched. Containers, logs, and temporary credentials are removed on exit.
`HOST` overrides are rejected to avoid accidentally testing a live installation.

| Suite | Coverage |
| :--- | :--- |
| `private/hurl/test_cloud_passes.hurl` | Both accounts, session rotation/logout, folders, files, conflicts, favorites, search, thumbnails, byte ranges, ZIP downloads, sync, and cleanup |
| `private/hurl/test_cloud_fails.hurl` | Anonymous guards, CSRF and method enforcement, account validation, traversal, circular moves, conflicts, missing files, and invalid ranges |
| `private/hurl/test_passes.hurl` | CMS login, page creation/edit/deletion, upload validation, admin tables, and same-origin access |
| `private/hurl/test_fails.hurl` | Invalid credentials/CSRF/tokens, source and storage guards, anonymous admin access, and denied cross-origin requests |

For installer-specific checks, run either disposable integration test:

```bash
private/setup/test-native.sh 26.04 8.5
private/setup/test-native.sh 24.04 8.4 --add-php-ppa
```

Additional isolated security tests are described in
[private/security/README.md](../private/security/README.md).

## Linux client builds and tests

On a Linux machine with the [build dependencies](../clients/linux/README.md#build-and-verify) installed, run the following commands from the checkout root.

```sh
cd clients/linux
cargo fmt --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
packaging/build-deb.sh
```

The packaging script builds the desktop release binary and writes a native package to `dist/`. Run `packaging/build-deb.sh --cli` to build and package the headless client without GTK. For a website release, copy the verified AMD64 and ARM64 packages to `www/downloads/` at the checkout root and update the download links in the Linux guides.

Run `python3 tests/fixture.py` from `clients/linux` to exercise the sync engine against a disposable HTTPS server. Run `tests/desktop-smoke.sh` to check launcher activation, autostart settings, and token storage in a private keyring. The Linux guide lists [fixture prerequisites and tested desktops](../clients/linux/README.md#build-and-verify).

## Windows client builds and tests

On Windows, install the [Windows build prerequisites](../clients/windows/README.md#build-and-verify). From the checkout root in PowerShell, run the following commands.

```powershell
Set-Location clients/windows
cargo fmt --all --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\packaging\build-zip.ps1
```

The filesystem tests use temporary folders to check case-only renames, unsupported names, replacement races, junctions, and recovery. On a disposable HTTPS library, exercise password and authenticator sign-in, both sync directions, receive-only recovery, and restart with the saved token. Confirm that the tray menu stays available when settings closes. Copy the verified ZIP to `www/downloads/` for a website release.

## Apple client builds and tests

**Mac.** Xcode supports interactive development. For an ad-hoc universal build you can run on your own Mac, use the following commands. The resulting app runs in the menu bar. [Mac setup and Keychain access](../clients/macos/README.md)

```sh
xcodebuild -project clients/macos/AltusMac.xcodeproj -scheme AltusMac \
  -configuration Release -derivedDataPath clients/macos/build \
  ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- build
codesign --verify --strict --deep clients/macos/build/Build/Products/Release/Altus.app
open clients/macos/build/Build/Products/Release/Altus.app
```

For public distribution outside the Mac App Store, archive with the distributor’s Developer ID Application identity and notarize the signed build.

Run `clients/macos/Tests/integration.sh` on a Mac with Xcode, Python 3, PHP 8.4 or newer, and the server’s Composer dependencies installed in `public/vendor/`. It exercises a temporary server and sync folders, including token renewal, moves, deletes, conflicts, and receive-only behavior.

**iPhone and iPad.** Select an iOS 17 or later simulator in the **Altus** scheme and choose **Product → Test**. Keep Xcode’s normal simulator signing enabled so the app receives its shared App Group entitlement. The tests cover password and TOTP pairing, Keychain restoration, session renewal, token rejection, logout, the bundled interface, restored audio playback, offline downloads, scanned PDFs, and Share Extension staging. To check offline use interactively, star a folder, wait for **Available offline**, disconnect the simulator from your test server, and open a downloaded file from Favorites. [iOS setup and signing](../clients/ios/README.md) · [iOS test cases](../clients/ios/Tests)

## Android client builds and tests

Open the [Android Studio project](../clients/android/README.md) or use its Gradle wrapper. From the checkout root, with the Android SDK and a compatible JDK available:

```sh
cd clients/android
./gradlew :app:assembleDebug :app:lintDebug
./gradlew :app:connectedDebugAndroidTest
```

The connected tests need a running emulator or device. The pairing tests use a fixture transport and isolated preferences. For a device check, pair with a disposable HTTPS server, star a folder, and wait for its files to become available offline. Force-stop the app and relaunch it online and offline. Open a downloaded file, then log out while disconnected and relaunch to verify that it requires sign-in. Check the library and its drawer at phone width, the sidebar on a wide tablet, and both system themes. Try a system file picker, camera, scan, and Sharesheet with a disposable folder.
