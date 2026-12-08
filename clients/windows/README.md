# Altus Sync for Windows

Altus runs in the Windows notification area and syncs a File Explorer folder with your Altus server’s shared library. The portable build targets Windows 11 x64.

## Connect a folder

1. [Download Altus Sync for Windows](../../www/downloads/altus-sync-windows_0.1.0_x64.zip), extract the ZIP, and run **Altus Sync.exe** from a folder where you want to keep it. The package is unsigned.
2. Enter your server’s full HTTPS address, username, and password. Windows must trust the server’s TLS certificate.
3. Browse to a dedicated, empty folder on a local NTFS or ReFS drive. Allow space for the full library. Choose **Two-way sync** or **Receive only**, then select **Connect**. Enter the six-digit authenticator code if prompted.
4. Click the Altus icon in the notification area to open settings. If Windows puts it under the taskbar’s overflow arrow, open that menu to find it.

| Mode | What happens in the sync folder |
| --- | --- |
| **Two-way sync** | Additions, edits, moves, and deletions sync in both directions. When the same file changes on both sides, Altus keeps the server version under its original name and saves the local version as a separate conflict copy. |
| **Receive only** | The folder follows the server. Altus moves local additions and edits to **Open recovered files** in the tray menu and restores the server versions. |

Right-click the icon for **Sync now**, **Pause**, **Open sync folder**, **Open recovered files**, and **Quit Altus Sync**. Closing settings hides the window. Enable **Start with Windows** in settings to run Altus at sign-in.

## Recovery and account changes

- Altus pauses if it loses the original folder, encounters a junction or cloud placeholder, or finds names Windows cannot safely represent. Restore the original folder at its paired drive letter or rename the items and choose **Sync now**.
- Sign in again with the paired account if its saved token expires or is rotated. Altus stores that token in Windows Credential Manager, with sync state and recovered files under `%LOCALAPPDATA%\Altus Sync`.
- To change the server or sync folder, select **Disconnect** and pair a new empty folder. Disconnecting removes the saved token and keeps the synced and recovered files on disk.

## Build and verify

Install stable Rust with the `x86_64-pc-windows-msvc` target and Visual Studio Build Tools with **Desktop development with C++** and a Windows SDK. Run these commands in PowerShell from the checkout root.

```powershell
Set-Location clients/windows
cargo fmt --all --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\packaging\build-zip.ps1
```

The package script writes the ZIP and prints its SHA-256 hash. The archive is placed in `dist/`. Source is shared with the Linux client for the HTTPS protocol, SQLite sync state, and reconciliation engine. [Developer checks](../../docs/development.md#windows-client-builds-and-tests)
