# Install Altus

Choose Docker for a local trial or Ubuntu for a persistent server. Run the commands on the machine that will hold your files. Give each installation its own database and storage. To move an existing library, start with [operations](operations.md).

## Local development with Docker

You need Git, OpenSSL, Docker with Compose, and [mkcert](https://github.com/FiloSottile/mkcert)
for a locally trusted HTTPS certificate. Start Docker before continuing.

1. Clone the project, then enter it:

   ```bash
   git clone https://github.com/fellowgeek/altus.git
   cd altus
   ```

2. For a **new installation**, prepare configuration and an empty database:

   ```bash
   cp public/settings.docker.sample.php public/settings.php
   touch data.sqlite3
   mkdir -p storage logs
   openssl rand -hex 16
   ```

   Open `public/settings.php` in your editor. Replace `CHANGE_ME_WITH_SETUP` with
   the 32 characters printed by the last command. Keep this secret with your
   database. For existing data, retain its matching settings and secret instead
   of copying the sample. Do not use native Ubuntu settings with Docker.

3. The supplied Compose file publishes ports on every network interface. For a
   local trial, edit the two port mappings under `web.ports` in
   `docker-compose.yml` to bind them to loopback:

   ```yaml
   ports:
     - "127.0.0.1:80:80"
     - "127.0.0.1:443:443"
   ```

   Start Docker, create the local certificate, install dependencies, and start the app:

   ```bash
   mkcert -install
   mkcert -cert-file private/cert.pem -key-file private/key.pem localhost altus.test 127.0.0.1 ::1
   docker compose run --rm composer_installation
   docker compose up -d web php
   ```

   Ports 80 and 443 must be free. Keep this development setup on your own machine;
   it enables automatic schema creation and uses known initial passwords.

   On Linux hosts with native bind-mount permissions, give the PHP worker access
   to the **new** database and empty directories before the first visit:

   ```bash
   docker compose exec --user root php chown www-data /data/data.sqlite3 /storage /logs
   ```

4. Visit the [local cloud sign-in page](https://localhost/cloud/). A fresh development
   database creates **`user` / `user`** for cloud access and **`admin` / `admin`**
   for administration. Sign in to the cloud as each account and change its password under **Account Settings → Security**. Existing databases
   retain their current passwords. Use `docker compose down` to stop the app;
   files and the database remain on disk.

## Ubuntu server installation

You need an Ubuntu server, SSH access, a sudo-capable account, Git, and an HTTPS
hostname with a trusted certificate or HTTPS proxy. Use a checkout owned by your
normal deployment account. The installer configures PHP and dependencies; you
configure Nginx and HTTPS separately.

1. In your **server's SSH terminal**, choose a parent folder for the checkout:

   ```bash
   sudo apt-get update
   sudo apt-get install -y git
   git clone https://github.com/fellowgeek/altus.git
   cd altus
   ```

2. If the library will live on a mounted drive, choose its location before
   running setup. See [external storage and existing installations](operations.md#storage-and-existing-installations).
   For a fresh installation in the checkout, run the command for your Ubuntu version:

   ```bash
   # Ubuntu 26.04: distribution PHP packages
   sudo ./setup.sh --php-version 8.5
   ```

   ```bash
   # Ubuntu 24.04: explicitly opt into the third-party PHP package repository
   sudo ./setup.sh --php-version 8.4 --add-php-ppa
   ```

   Setup creates `public/settings.php`, `var/data.sqlite3`, and the `altus`
   service account. It restarts the selected PHP-FPM service, including any other
   pools using it. It leaves Nginx, certificates, and firewall rules alone.
   Root-owned deployments show a warning and require typing **yes**.

3. Save the generated **`user`** and **`admin`** passwords shown when setup
   finishes. A root-only copy remains in `var/initial-credentials.txt`:

   ```bash
   sudo cat var/initial-credentials.txt
   ```

   Rerunning setup keeps existing passwords and data; it does not reset accounts.

4. Follow the short [Nginx and HTTPS guide](nginx.md), choosing direct HTTPS
   or an HTTPS proxy. It includes a Tailscale-only option and explains every
   placeholder. Then open **your configured HTTPS hostname**, choose **Open
   cloud**, and sign in as `user`. The footer **Login** link is for `admin` CMS
   administration. Change both passwords and enable two-factor authentication
   in account settings. HTTP sign-in will not work with secure session cookies.

Once signed in, [upload your first file](../README.md#use-your-library) or [connect a desktop or mobile device](../README.md#connect-your-devices).
