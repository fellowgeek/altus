# Altus for iPhone and iPad

Browse your Altus library, scan documents into a folder, and download Favorites for offline use. You can run the app from source now. An App Store release is planned.

## Run from Xcode

1. Start an [Altus server](../../docs/install.md) or get the HTTPS address of an existing one. You’ll need a cloud account on that server.
2. On a Mac with Xcode and an iOS 17 or later simulator runtime, open [Altus.xcodeproj](Altus.xcodeproj). Select the **Altus** scheme and an iPhone or iPad simulator, then choose **Product → Run**.
3. Enter the server’s base address, for example `https://cloud.example.com`. For Docker running on the same Mac, use `https://localhost`. With the simulator booted, you can add the Docker development certificate authority from the Mac’s terminal:

   ```sh
   xcrun simctl keychain booted add-root-cert "$(mkcert -CAROOT)/rootCA.pem"
   ```

4. Sign in with your Altus username, password, and authenticator code if prompted. Open **Home** to browse your folders.

If connection fails, the message below **Server address** explains what to check. Verify the hostname, HTTPS certificate, and base path. From the sign-in screen, **Change server** clears the saved address, device session, token, and downloaded Favorites immediately, even offline.

**For a physical device**, choose it as the run destination and use a server hostname reachable from the device with a certificate it trusts. In **Signing & Capabilities**, select your team for the app and Share Extension. Assign bundle identifiers your team can sign and enable the same App Group on both targets. If you change the group identifier, update both entitlements and the shared inbox constant. [App entitlements](Altus/Altus.entitlements) · [Extension entitlements](Share/Share.entitlements) · [Shared inbox](Altus/SharedInbox.swift)

The app saves your account’s API token in this device’s Keychain after sign-in. It uses the token to renew expired sessions automatically, including after a relaunch. Signing out removes the saved token from this device. If the server rejects the token, sign in again. When upgrading from a version that saved only a session cookie, your current session works until it expires. Automatic renewal starts the next time you sign in with your password and any required authenticator code.

## Use it day to day

A thin bar below the toolbar tracks uploads and disappears two seconds after the last transfer finishes. Use **+ / New → Cancel current upload** to stop the active file, or **Retry uploads** to retry a failed transfer.

- **Take a photo.** Open the destination folder, tap **+ → Take a Photo**, then tap **Use Photo** after taking the picture. Altus uploads the JPEG to that folder.
- **Upload or scan.** From **+**, pick a file or choose **Scan Document** to save the scanned pages as one PDF in the open folder.
- **Import from another app.** Choose **Altus** in the system Share Sheet. In Altus, open the destination folder and tap **+ → Upload shared files here**.
- **Read or listen offline.** Star a file or folder while connected and wait for **Available offline**. Open **Favorites** to preview downloaded files or play a track. Starring a folder includes its contents. Signing out clears the local downloads and saved session.
- **Unlock with Face ID.** After signing in on a device with Face ID enrolled, choose **Use Face ID**. On a later cold launch, tap **Unlock with Face ID**. If Face ID is unavailable, **Use password** lets you clear the saved session and offline downloads and sign in again.

## Play a music folder

Tap a track to start there. **Play folder** follows the folder’s current sort order, wraps to the beginning, and stops after every track has played once. **Shuffle folder** keeps the current track first and plays the others in random order. **Loop folder** repeats the folder. **One file once** plays only the file you opened. Altus remembers your chosen mode. When offline, the queue includes audio already downloaded from that folder.

Tap the **Cast** icon beside the track controls and choose a speaker, TV, or speaker group on the same network. Allow **Local Network** when prompted. The phone streams the queued audio to the receiver over local Wi-Fi. It reads downloaded Favorites from storage and fetches other tracks through its authenticated Altus connection. This works with a server behind Tailscale when the phone is on the tailnet.

For folder playback, Altus prepares a continuous audio file on the phone before the speaker starts. This lets the receiver buffer across song changes and keep playing that audio when you lock the screen. Altus shows the current song and lets you seek or skip within the folder. The speaker displays **Altus music folder** while playing the combined file. **One file once** streams the original track.

Keep the phone on Wi-Fi. The amount of audio that continues with the screen locked depends on the receiver’s buffer. Altus spends up to five seconds preparing the start of the queue, with at most 12 songs and 16 MiB of source audio. It queues the remaining songs individually. If preparation takes too long or the first two songs cannot be combined, it starts the original file queue. If the speaker runs out of buffered audio while iOS has suspended Altus, reopen the app to continue. Temporary audio is removed when the queue changes or casting ends.

If Altus cannot open the local listener, it can request 24-hour file links from an updated server that the receiver can reach over trusted HTTPS. Disconnecting returns the current track to the phone, paused.

[How the mobile app works](../../ARCHITECTURE.md#iphone-and-ipad) · [Client tests](../../docs/development.md#apple-client-builds-and-tests) · [Altus project](../../README.md)
