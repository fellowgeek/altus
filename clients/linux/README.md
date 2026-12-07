# Altus Sync for Linux

Altus Sync keeps a complete local copy of the server’s shared library. Open **Altus Sync** from the application launcher to connect a folder or adjust Settings. Opening it again brings the existing window forward.

Use [`altus-sync-cli`](#headless-linux) for an SSH session, Linux server, or container. Both clients use the same sync engine.

## Install

Packages built on Ubuntu 24.04 LTS are available for [Intel and AMD 64-bit computers](dist/altus-sync_0.1.3_amd64.deb) and [64-bit ARM computers](dist/altus-sync_0.1.3_arm64.deb). Check your architecture with `dpkg --print-architecture`. Run the installation command from the directory containing the downloaded package.

```sh
sudo apt install "./altus-sync_0.1.3_$(dpkg --print-architecture).deb"
```

If you are updating a running copy, choose **Quit Altus** in Settings and reopen **Altus Sync** from the launcher to use the new version. Your folder pairing carries over.

The blue cloud icon identifies **Altus Sync** in the application launcher. The package also installs `altus-sync`. A compatible desktop needs GTK 4.10 or later, libadwaita 1, a session D-Bus, OpenSSL 3, SQLite, trusted CA certificates and a freedesktop Secret Service provider such as GNOME Keyring. The client uses Linux procfs, inotify and same-filesystem atomic renames. Use a native, case-sensitive local filesystem. Earlier Ubuntu releases, network filesystems and Flatpak/Snap confinement have not been qualified.

## Connect a folder

1. Enter the HTTPS base address of your Altus installation, for example `https://cloud.example.org/`. If you use a private CA, install its certificate in your system trust store. Enter the username and password for an account with cloud access.
2. Choose an **empty** folder, including hidden files, outside Trash and the client’s application data. Choose the sync mode and download limit you want, then select **Sign In**. If prompted, enter the current code from your authenticator.
3. Allow your desktop keyring to save the account token. Altus obtains it through the server’s completed password or TOTP login response. At startup and after session expiry, the token renews the session. File transfers use the session cookie and CSRF token. Passwords, tokens and cookies stay out of the sync database.
4. Leave the client running for the first download. Empty folders appear too. The progress line shows transfer percentages and counts completed files. Downloads start at paced intervals with two concurrent transfers by default. Settings accepts one through eight. Completed files survive a restart. An interrupted file restarts from its beginning because the server’s attachment endpoint sends the whole file.

If the keyring is locked, unlock it in your desktop session and choose **Sync Now**. Allow any keyring access prompt. If the account token was removed or rotated, choose **Sign In Again** with the same account. Connection and keyring errors preserve the folder pairing.

## Everyday use

| Setting or action | Behavior |
| --- | --- |
| **Two-way** | Local and cloud additions, edits, moves, renames and deletions sync. Every account with cloud access sees the result. If both sides edit a file, the cloud version keeps the original name and a local conflict copy syncs alongside it. |
| **Receive only** | Cloud changes download. Altus restores locally deleted files and directories and moves divergent local content into **Recovered Files** outside the sync folder. |
| **Pause / Resume** | Pause holds the current pairing and inventory. Resume reconciles both sides before transferring changes. |
| **Launch at login** | Opt-in. Altus creates a user autostart entry under `$XDG_CONFIG_HOME/autostart` (normally `~/.config/autostart`). A paired client starts in the background. Uncheck the option to remove the entry. |
| **Disconnect** | Removes the local saved token and pairing. The files in the sync folder, recovery folder and cloud remain available. Unlock the keyring if removal needs access. |

A mode change stops queued writes. A request already sent to the server can finish before the new mode takes effect. The worker reconciles again under the selected mode. Closing the Settings window keeps the client running. **Quit Altus** exits.

The gear in the desktop panel uses the StatusNotifierItem tray host. Each menu icon follows the menu’s foreground color. Its menu includes status and transfer progress, **Open Sync Folder**, **Sync Now**, **Pause/Resume**, **Settings** and **Quit**. GNOME needs a StatusNotifier/AppIndicator extension for the tray. KDE Plasma usually supplies a host. The launcher and Settings window also work without one.

## Recovery and drive changes

To follow sync activity, run `tail -F "${XDG_STATE_HOME:-$HOME/.local/state}/altus-sync/sync.log"`. The private log records timestamps, completed transfers, skipped Finder icons and errors. Altus keeps the previous 5 MiB log beside it as `sync.log.1`.

Finder stores custom folder artwork in a file named `Icon` followed by a carriage return. Linux skips this file on the server and in the paired folder. An ordinary file named `Icon` syncs normally.

The sync folder contains a hidden `.altus-pairing` marker. Keep it with the folder. Altus checks the marker, the directory’s identity and the mounted filesystem before interpreting missing paths as deletions. A missing, unreadable, replaced or trashed root pauses sync. This also covers an accessible empty mount point after drive removal.

Restore the original folder from Trash or remount the original drive at the paired path. Restore read and traversal permissions throughout the tree, then choose **Sync Now**. Altus also retries periodically. If Linux assigns a different device identity, or you intentionally replaced the folder or server library, retain your existing files, disconnect and pair a new empty folder.

Find **Recovered Files** in `$XDG_STATE_HOME/altus-sync/Recovered Files`, normally `~/.local/state/altus-sync/Recovered Files`. Receive-only restores and incoming cloud deletions can place files here. Compare recovered content before copying it back. In two-way mode, copying a recovered file into the sync folder uploads it.

The client syncs ordinary files and directories under your Linux user account. Symlinks, special files, nested mounts and names unsupported by the server pause a scan. Move the unsupported entry out of the paired tree to continue. The client reserves `.altus-pairing` and the `.altus-transfer-` staging prefix. Ownership, ACLs, executable bits and extended attributes are local filesystem metadata.

## Headless Linux

Install the CLI package for Ubuntu 24.04 LTS on [Intel or AMD 64-bit computers](dist/altus-sync-cli_0.1.3_amd64.deb) or [64-bit ARM computers](dist/altus-sync-cli_0.1.3_arm64.deb). Run the command from the directory containing your download.

```sh
sudo apt install "./altus-sync-cli_0.1.3_$(dpkg --print-architecture).deb"
```

To build from source with Rust and Cargo on Ubuntu 24.04, install the build dependencies and run these commands from the repository root.

```sh
sudo apt install build-essential pkg-config libsqlite3-dev libssl-dev ca-certificates
cargo install --locked --no-default-features --bin altus-sync-cli --path clients/linux
```

For a Cargo install, make sure Cargo’s bin directory, usually `~/.cargo/bin`, is on your `PATH`. The CLI uses the system certificate trust store, OpenSSL and SQLite. It runs without GTK, a display, a desktop session or a keyring.

```sh
mkdir -p "$HOME/Altus"
altus-sync-cli setup
```

The setup wizard asks for the server’s HTTPS base address, the path to an existing empty folder, the sync mode, and your Altus username and password. If two-factor authentication is enabled, it asks for your current authenticator code. The password and code are hidden as you type. Setup defaults to **receive-only**. Select **two-way** to send local additions, changes, and deletions to the shared library.

Run `altus-sync-cli run` for continuous sync in the foreground or `altus-sync-cli sync` for a single reconciliation. Running `altus-sync-cli` with no arguments opens the wizard on first use in a terminal and starts continuous sync once paired. `altus-sync-cli status` shows the current pairing and mode.

The CLI stores its pairing, inventory, and **Recovered Files** under `${XDG_STATE_HOME:-$HOME/.local/state}/altus-sync-cli`. Its API token lives in an owner-only file in that directory. Keep the state directory private and outside the synced folder. Use `--state-dir /absolute/path` before the command to select another state directory. Give the desktop and CLI separate empty folders when pairing them on the same machine.

### Run at boot with systemd

Accept the service option in the setup wizard, or run this from an SSH or local login as the Linux user who owns the sync folder.

```sh
altus-sync-cli install-service
systemctl --user status altus-sync-cli.service
journalctl --user -u altus-sync-cli.service -f
```

Installation starts the service and enables [systemd user lingering](https://www.freedesktop.org/software/systemd/man/latest/loginctl.html), which starts the service at boot and keeps it running after logout. If your distribution requires administrator permission to enable lingering, run `sudo loginctl enable-linger "$USER"` and retry as the sync user.

Stop foreground sync or run `systemctl --user stop altus-sync-cli.service` before changing the mode with `altus-sync-cli mode two-way` or `altus-sync-cli mode receive-only`. Follow the same procedure to sign in again with `altus-sync-cli setup` after an API token rotation. Restart the service with `systemctl --user start altus-sync-cli.service`.

`altus-sync-cli uninstall-service` stops and removes the service. It leaves the pairing and files in place and keeps lingering enabled for the user account. Once sync is stopped, `altus-sync-cli disconnect` removes the pairing and token and keeps the local and cloud files.

### Run in Docker

From the repository root, build the image, pair with an interactive one-off container, then start the sync container.

```sh
docker build -t altus-sync-cli clients/linux
docker run --rm -it -v altus-cli-state:/var/lib/altus -v altus-cli-files:/sync \
  altus-sync-cli setup
docker run -d --name altus-sync --restart unless-stopped \
  -v altus-cli-state:/var/lib/altus -v altus-cli-files:/sync altus-sync-cli
docker logs -f altus-sync
```

Enter `/sync` when the wizard asks for the empty folder. Reuse both volumes across container restarts. To sync into a host directory on Linux, replace the files volume with a bind mount to an empty directory writable by UID and GID 10001. Keep the state and data mounts at the same paths for setup and continuous sync. To trust a private certificate authority, build a derived image with that CA installed in its system trust store.

## Build and verify

On Ubuntu 24.04, install the following packages and a current stable Rust toolchain with Cargo, rustfmt and Clippy. The release toolchain used here was Rust 1.100.1.

```sh
sudo apt install build-essential pkg-config libgtk-4-dev libadwaita-1-dev libsqlite3-dev libssl-dev libdbus-1-dev
cargo fmt --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
cargo build --locked --release
./target/release/altus-sync
```

Run these commands in `clients/linux`. To run the engine checks without building GTK or opening a display, use `cargo test --locked --no-default-features`. Install `dpkg-dev` and run `packaging/build-deb.sh` to package the desktop app or `packaging/build-deb.sh --cli` to package the headless client.

The network suite copies the server code and Composer dependencies into a temporary directory. It creates its own database, library, HTTPS certificate, PHP sessions and in-memory credential provider. It requires Python 3, OpenSSL, PHP 8.4 or later with the [server extensions](../../docs/install.md), and the installed dependencies in `public/vendor`.

```sh
python3 tests/fixture.py
```

To exercise the headless binary with the same disposable server, including terminal TOTP setup and both sync modes, run:

```sh
cargo build --locked --no-default-features --bin altus-sync-cli
python3 tests/fixture.py --cli-binary target/debug/altus-sync-cli
```

Run the same fixture with `--mount-test` inside a disposable Linux mount namespace with mount privileges to exercise an actual tmpfs unmount. Run it as an ordinary user to exercise unreadable directories. The suite checks shared inventory across accounts, pagination, TOTP, session renewal, interrupted downloads, uncertain upload receipts, conflicts, mode switches, watcher rescan signals and the complete paginated server inventory after each unsafe-root scenario.

`tests/desktop-smoke.sh` uses a private session bus, GNOME Keyring, Xvfb, Openbox and xdotool to exercise token storage, launch-at-login settings and launcher activation without a tray host. It also checks that Settings paints an opaque background in light and dark mode when the theme requests transparency. On Ubuntu these tools are supplied by `dbus-x11 gnome-keyring xvfb xauth openbox xdotool`. The fixture and desktop checks are explicitly invoked because each needs its own services.

### Verified environments

| Environment | Checks performed |
| --- | --- |
| Ubuntu 24.04 ARM64 and AMD64 build environments | Cargo formatting, Clippy with warnings treated as errors, tests and native release packages. |
| Ubuntu 26.04 ARM64 and AMD64 test environments | Disposable PHP 8.5 HTTPS server, SQLite and sync engine, including an unprivileged permission test and an actual tmpfs unmount. |
| Ubuntu 24.04 ARM64 with Xvfb and Openbox | Installed package, actual Secret Service token storage and removal, autostart entry creation and removal, closing Settings and presenting the same window on a second launch without a tray. |
| Ubuntu 26.04.1 AMD64, GNOME 50 on Wayland | Automated interaction with the running desktop. The launcher presented Settings, the Ubuntu AppIndicator extension registered the gear and menu, and a separate private session bus and keyring exercised sign-in, filesystem-triggered upload, pause, resume and disconnect. The Settings window was also visually checked over RDP with GTK’s default renderer. |

KDE Plasma, a full logout/login autostart cycle, and distributions outside Ubuntu have not been tested.

### Source guide

- [HTTP and credentials](src/cloud.rs) implements login, session renewal, conditional requests and streaming.
- [Filesystem operations](src/disk.rs) validates root and mount identities, pins directory handles, installs files atomically and recovers divergent content.
- [SQLite state](src/state.rs) commits each inventory page with its cursor and records which revisions actually reached disk.
- [Reconciliation](src/engine.rs) applies cloud changes, detects local moves, preserves conflicts and guards each mutation.
- [Worker](src/service.rs) serializes desktop settings and sync work. [Watcher](src/watch.rs) coalesces filesystem notifications. The [command-line client](src/cli/main.rs), [GTK application](src/main.rs), and [tray](src/tray.rs) expose sync on Linux.
