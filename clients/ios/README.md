# Altus for iPhone and iPad

Open `Altus.xcodeproj` and run the Altus scheme on an iPhone or iPad simulator using iOS 17 or later. For hardware, select your signing team and a bundle identifier available to it.

The app target derives from the bundled `../enClose/iOS-Swift` template at revision `e3972a1`. Its bridge and license are included locally. The existing enClose selector dispatch handles calls to `AltusController`, which restricts the interface to messages from the bundled main document. Bridge argument logging is disabled because login requests carry credentials.

The iPhone and iPad interface lives in `Altus/www`. Edit the HTML, styles, scripts, icons and fonts directly in that folder. Xcode copies the entire folder into the app through Copy Bundle Resources. The PHP web theme is maintained separately.

## Connect to the development server

Run `docker compose up -d` from the repository root. Enter `https://localhost` in the simulator. The simulator must trust the CA that signed the development certificate. On hardware, use a reachable HTTPS hostname covered by the certificate. The app validates TLS using the operating system's trust store.

## Mobile behavior

The interface follows the device’s light or dark appearance at launch and while open. Accent colors remain configurable in Appearance settings.

Swift handles the authenticated PHP session, protected Keychain persistence, file downloads, Quick Look previews, system sharing, and audio playback. Favorite files and the contents of favorite folders download to protected Application Support. Once downloaded, they can be opened from the Favorites view when the server is unreachable. Reconnecting refreshes the local library.

The Share Extension stages incoming files in the app group. In Altus, open the destination folder and choose **Upload shared files here** from the + menu. Files picked or scanned inside Altus start uploading to the open folder automatically, one at a time. For hardware signing, assign both targets to the same team and provision the shared App Group specified in their entitlements. If changing the App Group identifier, update both entitlement files and `SharedInbox.group`.

### Face ID

After successful password and any required TOTP verification, an iPhone or iPad with Face ID enrolled offers **Use Face ID**. Accept the offer and complete the system prompt. Close Altus fully and reopen it, then tap **Unlock with Face ID**. A successful match restores the saved session and its offline Favorites. Returning from another app in the same running session keeps playback and browsing active.

An expired server session requires a fresh login. If Face ID is unavailable or enrollment changes, **Use password** lets you remove the previous session and its downloads before signing in again. Signing out clears Face ID for that account on this device.

## Verification

Select an iPhone or iPad simulator and use **Product → Test** in the Altus scheme. The tests exercise playback of a restored, extensionless cache entry and independent staging of shared files with the same name. Both use temporary test data.

For an end-to-end offline check, star a folder with a nested audio file, wait for **Available offline**, disconnect the test server, and reopen Altus. Play and seek the cached track, then use its download action to open the system Share Sheet. Signing out removes the account’s local Favorites and saved session.

## Phased implementation plan

| Phase | Implementation and integration points | Acceptance check |
| --- | --- | --- |
| 1. Project and backend | Derive a universal target from the local enClose Swift template. Bundle the mobile frontend from `Altus/www` as an Xcode folder resource. Start the PHP and Nginx services with Compose. | Cold launch shows the server-address form before authentication. The shell loads with the backend disconnected. |
| 2. Authentication and files | Route the bundled page’s requests through the enClose `altusRequest` method on `AltusController`. Use `connect`, `state` and `api` for server setup, CSRF, login, TOTP verification, session restoration and file or folder operations. Keep the authenticated session in Keychain. | Recover from an incorrect TOTP, relaunch with a saved session, then sign out and confirm the session is cleared. |
| 3. Offline Favorites | Enumerate favorite files and folders using the existing list endpoints. Traverse pinned folders, deduplicate overlapping pins and download into an account-scoped library. Expose per-file status through `availability` and allow failed downloads to retry. | After disconnecting the backend, open a nested favorite. Remove a parent pin and confirm independently starred children remain available. |
| 4. Sharing and playback | Connect `preview`, `export` and `exportMany` to native presentations. Stage incoming Share Extension files in the App Group, then upload to the chosen folder. Connect `audio` to AVPlayer, the playback audio session, Now Playing metadata and system transport controls. | Import from Photos, cancel an upload without losing its staged file, export on iPad, and play a cached track while the simulator display is off. |
| 5. Responsive UI and release | Maintain the mobile interface in `Altus/www`, adapt touch controls and iPad popovers, and follow system appearance on launch and while running. Handle connection loss, reconnection and account cleanup. Build both simulator and device Release configurations. | Change appearance on each simulator with Altus open, rotate iPad, and verify cached access and sign-out cleanup. Device signing, installation and physical lock-screen checks are the owner’s final validation. |
