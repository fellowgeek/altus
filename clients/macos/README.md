# Altus for Mac

Altus runs in the menu bar and keeps a Finder folder synchronized with your server’s shared library. You can build it from source now. A signed Mac download is planned.

## Run from Xcode

1. Start an [Altus server](../../docs/install.md) or get the HTTPS address of one you already use. Use a certificate trusted by your Mac.
2. On a Mac with Xcode, open [AltusMac.xcodeproj](AltusMac.xcodeproj). Select the **AltusMac** scheme and **My Mac**. Under **Signing & Capabilities**, select a signing team available to you, then choose **Product → Run**. The target uses Xcode’s recommended macOS deployment version. You can also [build a local copy from Terminal](../../docs/development.md#apple-client-builds-and-tests).
3. Click the Altus menu bar icon, open **Settings**, and enter your server’s address, username, and password. For Docker running on this Mac, use `https://localhost`. Enter your authenticator code if prompted.
4. Pick a sync mode, then click **Choose Empty Folder…**. Allow space for the full library. The first download includes empty directories and resumes completed files after a restart.

## Work in Finder

| Mode | What happens to your files |
| --- | --- |
| **Two-way** (default) | Additions, edits, moves, and deletions sync in both directions. If a file changes on both sides, the server version keeps its name and the Mac uploads a separate conflict copy. |
| **Receive only** | The folder follows the server. If you edit a local file, Altus preserves the local change under **Open Recovered Files** in the gear menu and restores the cloud version. |

The menu shows transfer progress and lets you pause, resume, or choose **Sync Now**. Place the built app in Applications before enabling **Launch at login** in Settings. For files copied directly onto the server, run **Quick Sync** in the web app first.

## Why macOS asks for a Keychain password

After you pair Altus, macOS may ask permission for **Altus** to read **“Altus Mac API token”** from your **login** keychain. Enter your **login keychain password** in the macOS dialog. This is usually the password you use to log in to your Mac. If you set a separate keychain password, use that password. Your Altus server password and authenticator code belong in the Altus sign-in form.

- **Always Allow** lets this copy of Altus read the saved token for unattended sync. With the login keychain unlocked, subsequent launches and session renewals normally happen silently.
- **Allow** approves this read only. Expect another prompt the next time Altus reads the token, typically when the app next launches or the server session expires.
- **Deny** prevents this read. Altus needs access to the token to reconnect and resume syncing.

Ordinary uploads and downloads use the active session. There is no per-file prompt or fixed prompt schedule. A locked login keychain may need unlocking, and installing a different ad-hoc build can trigger a fresh approval because macOS can identify it as a different copy of Altus. [Apple’s guide to Keychain access](https://support.apple.com/guide/mac-help/kychn002/mac)

[How desktop sync works](../../ARCHITECTURE.md#desktop-sync) · [Builds and tests](../../docs/development.md#apple-client-builds-and-tests) · [Altus project](../../README.md)
