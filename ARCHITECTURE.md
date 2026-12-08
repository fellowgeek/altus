# How Altus works

An Altus server holds one shared file library. The filesystem holds the bytes in ordinary folders. SQLite indexes the library so clients can browse by name, search across folders, or ask what changed since their last visit. Each account has its own credentials and two-factor settings. The creator recorded on an item does not partition the library.

```mermaid
flowchart LR
    Web[Web browser] --> HTTPS[Nginx]
    Desktop[Windows, Linux, or Mac sync folder] --> HTTPS
    Mobile[Android, iPhone or iPad] --> HTTPS
    HTTPS --> PHP[PHP-FPM and ohCRUD]
    PHP --> DB[(SQLite index and change journal)]
    PHP --> Disk[Storage directory]
    Import[Finder, SMB, or rsync on the host] --> Disk
```

## From a URL to a file

Nginx serves static interface assets and forwards application requests to the PHP entry point. The CMS serves the landing page at `/`. The cloud shell at `/cloud/` loads the HTML and JavaScript file browser with session and CSRF information. Its requests to `/api/v1/` pass through the ohCRUD router’s method, permission, and request checks. [Routes](public/routes.php) · [Cloud shell](public/app/controllers/cApp.php) · [Framework reference](docs/DOCUMENTATION.md)

For a preview or download, the client requests a file by ID. The streaming controller resolves the indexed path inside storage, chooses the response type and disposition, and reads the file in chunks. A media player can request a byte range and receive just that portion with HTTP 206, for example when seeking ahead in a video. ZIP downloads take a list of file IDs. Cloud storage stays outside the public web root. [Streaming controller](public/app/controllers/cStream.php) · [Nginx configuration](docs/nginx.md)

## Files on disk and in SQLite

If you upload `Trips/coast.jpg`, you can find it at `storage/Trips/coast.jpg` on the host. The `Folders` and `CloudFiles` tables store relative paths and an indexed SHA-256 hash of each path. IDs connect folders to their parents and files to folders. File records also carry size, modification time, and MIME type. [Folder model](public/app/models/mFolders.php) · [File model](public/app/models/mCloudFiles.php)

A rename in the browser changes the name on disk and updates its index entry. Moving a folder also updates the paths and hashes of its descendants. Deleting a file removes its bytes from storage. An inactive database entry is metadata and cannot restore those bytes. [Folder operations](public/app/controllers/cFolders.php) · [File operations](public/app/controllers/cCloudFiles.php) · [Backups](docs/operations.md#backups-and-updates)

### What Quick Sync scans

A host-side copy changes the filesystem before SQLite knows about it. **Quick Sync** walks storage, reconciles folders from parents to children, and records new and changed files in a database transaction. It marks missing entries inactive and can reactivate an existing entry when its path reappears. File changes are detected from size and modification time. If an external tool preserves both while replacing the contents, update the modification time and scan again. [Sync controller](public/app/controllers/cSync.php)

<a id="mac-sync"></a>

## Desktop sync

The Windows, Linux, and Mac clients each keep a full local copy and track revisions in the server’s SQLite change journal. The first authenticated inventory request initializes the journal and records the current inventory. SQLite triggers then record changes to indexed paths, file contents, and active status. A web or mobile upload enters the journal as part of its database write. A direct server-side copy enters through Quick Sync. [Change journal](public/app/models/DesktopChanges.php) · [Inventory endpoint](public/app/controllers/cDesktop.php)

Desktop clients read up to 512 changes per page, check for remote updates every 30 seconds, and respond to local filesystem events. Conditional writes carry the server’s library identity and last observed revision. When the server rejects a stale revision, the client fetches changes before retrying. The browser can request just the current revision to refresh an open view. [Windows and Linux sync engine](clients/linux/src/engine.rs) · [Mac sync engine](clients/macos/Altus/SyncEngine.swift) · [Web client](public/themes/altus/assets/js/altus.js)

Interactive pairing requests the account’s API token after successful sign-in, including any required two-factor challenge. The Linux desktop client stores that token in a freedesktop Secret Service keyring, the Linux CLI in an owner-only file under its state directory, Windows in Windows Credential Manager, and macOS in the login keychain. Each client uses its saved token to renew its session. Transfers use the resulting session cookie and CSRF token. Rotating the account token affects clients relying on it for renewal. [Linux CLI setup](clients/linux/README.md#headless-linux) · [Mac connection and sync modes](clients/macos/README.md)

On Linux, filesystem events trigger a scan. Before sending a deletion, the client checks the pairing marker, directory and mount identities, and requires a complete, readable scan. If a drive disappears, sync pauses until the original folder is available again. [Linux filesystem checks](clients/linux/src/disk.rs) · [Folder recovery](clients/linux/README.md#recovery-and-drive-changes)

On Windows, the same Rust engine checks the folder’s volume and file ID, pairing marker, and directory entries before applying changes. It holds directory handles during disk operations and pauses on reparse points and Windows filename collisions. [Windows filesystem checks](clients/linux/src/disk/windows.rs) · [Windows folder setup](clients/windows/README.md)

## iPhone and iPad

The mobile interface ships inside the app. Swift stores the account API token in the device Keychain and exchanges it for a session on launch or after expiry. Requests from the web view, file transfers, and media playback use the session cookie. A Swift bridge connects its bundled web view to the authenticated server session, Keychain, Quick Look, and native media playback. Xcode and Gradle both package the shared mobile HTML, styles, and scripts, which live separately from the PHP web theme. [Mobile interface](clients/mobile-shared/www) · [Swift controller](clients/ios/Altus/AltusController.swift) · [Bundled enClose license](clients/ios/LICENSE-enClose)

Starring a file or folder queues its contents for protected, account-scoped offline storage. The Share Extension uses an App Group to stage incoming files until the user picks a destination in Altus. The server sees a normal file upload. [Offline library](clients/ios/Altus/OfflineLibrary.swift) · [Shared inbox](clients/ios/Altus/SharedInbox.swift) · [Run the iOS app](clients/ios/README.md)

## Android

Gradle packages the shared mobile HTML, CSS, JavaScript, and fonts with Android-specific styling and system Back handling. WebViewAssetLoader serves the APK assets at a local HTTPS origin. Only the main frame at that origin can call the native message listener. The native client holds the HTTP cookies and CSRF state. An Android Keystore key encrypts a pairing record bound to the server, account, and randomly named offline library. After relaunch, the client exchanges the token for a fresh session. [Build configuration](clients/android/app/build.gradle) · [Android bridge](clients/android/app/src/main/java/cloud/altus/android/MainActivity.java) · [Native transport](clients/android/app/src/main/java/cloud/altus/android/Cloud.java)

The app caches versioned Favorites in private storage, stages incoming Android content URIs in a durable upload queue, and grants external viewers temporary access to exported copies through FileProvider. Android camera capture and Google’s document scanner both feed the queue. [Android guide and platform differences](clients/android/README.md) · [Android privacy statement](www/privacy.html#android)
