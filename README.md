# Altus Personal Cloud

![Altus landing page with a blue sky, cloud backdrop, and an Open cloud button](docs/screenshots/landing-page.png)

Altus is a personal file library you host on your own computer or server. Upload a photo in the browser, open it from a synced folder on Windows, Linux, or Mac, or keep a favorite album on your phone for a trip. On the server, your files keep their original names and folder structure.

**One server holds one library.** Accounts have separate passwords and two-factor settings. Everyone with cloud access sees the same files, and an edit or deletion affects every connected client.

## Install the server

| Where you want to run Altus | Start here |
| --- | --- |
| On your computer to try it out | [Set up local HTTPS and start Altus with Docker Compose](docs/install.md#local-development-with-docker) |
| On an Ubuntu server for everyday use | [Set up Nginx and PHP-FPM on Ubuntu](docs/install.md#ubuntu-server-installation) |

If someone already hosts your library, ask them for its HTTPS address and your account details. You can connect directly from any client below.

## Use your library

Choose **Open cloud** on the landing page, or go directly to `/cloud/` on your server, and sign in. Choose **New → New Folder**, open the folder, then drag a file into it or choose **New → Upload File**. Open the file to preview it, or star it to find it again in **Favorites**.

Already have files on the server? Copy them into `storage/` and choose **Quick Sync** in the sidebar. Altus indexes the files where they are. For a library on a separate drive, follow the [storage and import guide](docs/operations.md#storage-and-existing-installations).

## Connect your devices

| Client | What you can do | How to run it |
| --- | --- | --- |
| Web | Browse, search, upload, and preview files in a desktop or mobile browser. | Open your server’s HTTPS address and choose **Open cloud**. |
| Windows | Keep a File Explorer folder in sync in two-way or receive-only mode. | [Download the tray app and connect a folder](clients/windows/README.md) |
| Mac | Keep a Finder folder in sync in two-way or receive-only mode. | [Build the menu bar app and connect a folder](clients/macos/README.md) |
| Linux | Sync a local folder in two-way or receive-only mode from a desktop, headless server, or container. | [Desktop setup](clients/linux/README.md) · [Command-line setup](clients/linux/README.md#headless-linux) |
| iPhone and iPad | Save Favorites offline, scan documents, and send files to Altus from the Share Sheet. | [Run the iOS app and connect your device](clients/ios/README.md) |
| Android phones and tablets | Browse, save Favorites offline, scan PDFs, and share files between apps. | [Build in Android Studio and connect your device](clients/android/README.md) |

Both Apple clients are available from source today. A signed Mac download and an iPhone and iPad App Store release are planned. Build the [Android client](clients/android/) from source using the [Android Studio setup guide](clients/android/README.md#run-from-android-studio).

## Go further

- **Run a server** — [Nginx and HTTPS](docs/nginx.md) · [Backups, updates, and troubleshooting](docs/operations.md)
- **Understand Altus** — [Storage, streaming, and client sync](ARCHITECTURE.md) · [Developer API and tests](docs/development.md)
- **Customize the landing page** — [CMS administration](docs/Admin.md) · [Themes](docs/Themes.md)

Altus is released under the [MIT License](LICENSE).
