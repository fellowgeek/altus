# Nginx and HTTPS

Complete the [Ubuntu installation](install.md#ubuntu-server-installation) first. The installer starts PHP-FPM. Nginx serves your HTTPS hostname and sends application requests to the Altus PHP-FPM socket.

## Configure the site

Point your hostname at the server. Have a trusted TLS certificate for that hostname and its private key on the server, with renewal in place.

For a new site, run these commands from the Altus checkout. If an Altus site already exists, back it up and merge the template changes into it before reloading.

```bash
sudo apt-get install -y nginx
pwd -P
sudo cp private/nginx.native.conf /etc/nginx/sites-available/altus
sudoedit /etc/nginx/sites-available/altus
```

In the [site template](../private/nginx.native.conf), replace the four placeholders:

- `@HOSTNAME@` — the hostname clients will open, such as `cloud.example.org`.
- `@ALTUS_ROOT@` — the checkout path printed by `pwd -P`. Keep `/public` at the end of the document root.
- `@CERTIFICATE_PATH@` — the absolute path to the full certificate chain.
- `@KEY_PATH@` — the absolute path to the matching private key.

Keep the supplied routing rules. They pass requests to `/run/php/altus.sock`, execute only the PHP front controller, and block direct access to storage and application source files.

## Enable and check HTTPS

Enable the site once. If it is already enabled, skip the symlink command. Test the configuration before reloading Nginx.

```bash
sudo ln -s /etc/nginx/sites-available/altus /etc/nginx/sites-enabled/altus
sudo nginx -t && sudo systemctl reload nginx
```

Open your HTTPS hostname, choose **Open cloud**, and sign in. Upload a file, preview it, and download it. Direct requests to `/storage/test.txt`, `/settings.php`, and `/composer.json` should return 404. For connection or permission errors, see [troubleshooting](operations.md).

For extra safety, restrict access to Altus to devices connected through a VPN such as Tailscale.
