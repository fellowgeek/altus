# Altus for Android

Browse a shared Altus library on a phone or tablet. Search, sort, switch between list and grid, organize files and folders, take photos, scan PDFs, and keep selected Favorites offline.

## Run from Android Studio

1. Clone the whole Altus repository. Open the `clients/android` directory in Android Studio. Gradle packages the [shared mobile interface](../mobile-shared/www) with Android’s bridge and styles.
2. In SDK Manager install Android SDK Platform 37.0 and the build tools requested by Gradle. Use the Gradle wrapper and Android Studio’s bundled JDK. Select the **app** run configuration and a phone or tablet running Android 9 (API 28) or later with a current Android System WebView or Chrome.
3. Choose **Run**, enter your server’s HTTPS base address, and sign in with your Altus username, password, and authenticator code if prompted. For a LAN server on Android 17 or later, allow **Nearby devices** when prompted.
4. Open **Home**. On a narrow screen, use the menu for navigation and **+** for new items. Wide tablets keep navigation beside the library. The app follows the device’s light or dark appearance.

If connection fails, the message below **Server address** explains what to check. Verify the hostname, HTTPS certificate, and base path. From the sign-in screen, **Change server** clears the saved address, device session, token, and downloaded Favorites immediately, even offline.

Use a certificate trusted by the device. On the Android emulator, `10.0.2.2` reaches the development Mac. The server certificate must cover the address you enter. For an HTTPS server on the Mac’s port 443 with a certificate for localhost, run `adb reverse tcp:8443 tcp:443` and enter `https://localhost:8443`. A debug build can trust a development CA installed through Android Settings. Release builds use system trust anchors. [Server installation](../../docs/install.md)

From this directory, run `./gradlew :app:assembleDebug` to build the APK at `app/build/outputs/apk/debug/app-debug.apk`. Install it on your selected device with Android Studio or `adb install -r app/build/outputs/apk/debug/app-debug.apk`. Android distribution is currently from source.

## Sign-in and offline use

After a completed password or two-factor sign-in, Altus encrypts the account API token with an Android Keystore key. It restores the session on relaunch and renews an expired session automatically. Network outages preserve the pairing. **Log Out** clears the device’s token, offline Favorites, and account-bound uploads even when disconnected. If a server administrator rotates the account token, pair again.

Star a file or folder while connected. A starred folder includes its descendants. A file’s action menu shows **Available offline** when its copy is ready. For a folder, open the sidebar and wait for **Favorites available offline** before disconnecting. Open **Favorites** to browse those copies. Favorites are read-only offline. Reopen the app to resume transfers, or use **Resume downloads** in the sidebar after a failure.

## Files, photos, and scans

A thin bar below the toolbar tracks uploads and disappears two seconds after the last transfer finishes. Use **+ / New → Cancel current upload** to stop the active file, or **Retry uploads** to retry a failed transfer.

- **Upload File** opens Android’s system picker. Select one or more documents. Altus stages them and uploads to the folder where you opened the picker. Name collisions keep both copies.
- **Take a Photo** uses the device camera app. Accept the photo to upload its full-size JPEG.
- **Scan Document** opens Google’s ML Kit scanner on supported Google Play services devices. Capture or import pages, adjust the crop, and confirm to upload one PDF. The first scan can require a component download. On devices without the scanner, use **Upload File** to import a PDF. [Google’s scanner requirements](https://developers.google.com/ml-kit/vision/doc-scanner/android)
- **Share into Altus** from another app. Open the destination folder, then choose **+ / New → Upload shared files here**. Failed uploads remain staged for **Retry uploads**. Canceling an active upload leaves it available for retry.
- **Preview and share**. Read text and Markdown in Altus or listen with its audio controls. Other file types open in a compatible Android app. Use the file’s share action to grant another app read access to a copy.

## Play a music folder

Tap a track to start there. **Play folder** follows the folder’s current sort order, wraps to the beginning, and stops after every track has played once. **Shuffle folder** keeps the current track first and plays the others in random order. **Loop folder** repeats the folder. **One file once** plays only the file you opened. Altus remembers your chosen mode. When offline, the queue includes audio already downloaded from that folder.

Tap the **Cast** icon beside the track controls and choose a speaker, TV, or speaker group on the same network. Cast discovery uses Google Play services. Allow **Nearby devices** when prompted. The phone streams the queued audio to the receiver over local Wi-Fi. It reads downloaded Favorites from storage and fetches other tracks through its authenticated Altus connection. This works with a server behind Tailscale when the phone is on the tailnet.

Keep the phone on Wi-Fi. Android runs a foreground service while the phone is serving music, so the speaker can start the next track with the screen off. Pausing playback or disconnecting the speaker releases the service. If Altus cannot open the local listener, it can request 24-hour file links from an updated server that the receiver can reach over trusted HTTPS. You can pause, seek, skip, or change playback mode from the phone. Disconnecting returns the current track to the phone, paused.

## Differences from iPhone and iPad

| Feature | Android behavior |
| --- | --- |
| Document scan | Uses Google Play services. Camera capture and file uploads work independently of the scanner. |
| App lock | The device screen lock protects access. The app has no additional biometric unlock prompt. |
| Offline transfers | Downloads run while the app process is alive and resume on the next launch. Android may stop the process in the background. |
| Previews and markup | Installed viewers handle photos, videos, PDFs, and office documents. Their edits do not write back into Altus. |
| Audio | Local playback downloads each track as needed. The phone serves queued tracks to nearby Cast receivers. Lock-screen transport controls, streaming before the download finishes, and playback restoration after process death are unavailable. |
| Import and export | The Android picker and Sharesheet support multiple files. The file action menu shares individual files. Tablet drag-and-drop import is unavailable. |
| Display and icons | Tablets support split-screen resizing. Dedicated external-display presentation and accent-matched launcher icons are unavailable. |

## Privacy

Open **Privacy policy** from sign-in or Settings for the Android statement, including while offline. Altus sends library traffic to your chosen server. The Cast SDK sends Google discovery and session diagnostics. Google’s ML Kit scanner processes pages on-device and sends Google usage and diagnostic metadata. The statement identifies the recipient, describes the metadata, and links to Google’s disclosures. [Android privacy statement](../../www/privacy.html#android)

[Architecture](../../ARCHITECTURE.md#android) · [Builds and tests](../../docs/development.md#android-client-builds-and-tests)
