# Accounts and sign-in

Altus keeps credentials in the SQLite `Users` table. The `user` account has cloud access at permission level 2. The `admin` account at level 1 can also manage CMS pages and accounts. Both see the same cloud library. Ubuntu setup generates a password for each initial account. Local Docker development uses the initial credentials in the [install guide](install.md).

## Password and two-factor sessions

The cloud login controller calls `Users::login`. For an account with two-factor authentication enabled, a valid password starts a pending challenge. `POST /api/v1/auth/verify` checks the authenticator code against that challenge in the same session. Successful authentication rotates the session and returns a new CSRF token. [Authentication controller](../public/app/controllers/cCloudAuth.php) · [Users implementation](../public/ohcrud/Users.php)

The password verification and encrypted account secrets depend on the installation secret. Preserve the matching `public/settings.php` whenever you back up or migrate the database. [Operations guide](operations.md)

<a id="desktop-pairing"></a>

## Device pairing

The Linux, Mac, Android, iPhone, and iPad clients request the account’s API token at interactive sign-in. If the account requires two-factor authentication, the server returns the token after it verifies the authenticator code. Linux stores the token in the desktop keyring through Secret Service. macOS uses the login keychain. iOS and iPadOS use the device Keychain with optional Face ID protection. Android encrypts its token with a device Keystore key. The client uses its saved token to obtain new sessions. An administrator can refresh account secrets in the CMS. Rotating the account token requires paired clients to authenticate again when they next need a session. [Linux keyring access](../clients/linux/README.md#connect-a-folder) · [Mac Keychain access](../clients/macos/README.md#why-macos-asks-for-a-keychain-password) · [Cloud API](development.md)
