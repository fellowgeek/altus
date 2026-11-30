# Manage the Altus site

The public landing page and its media belong to the built-in CMS. Sign in with the administrator account through **Login** in the landing-page footer. For personal files, use **Open cloud** or visit `/cloud/`.

| Task | Where to go |
| --- | --- |
| Edit the landing page | Open `/?action=edit`. Update the page content, theme, or layout, then save. |
| Manage accounts | Open `/?action=tables` and choose **Users**. Here you can create accounts, change passwords, and manage account tokens. Every cloud-enabled account has access to the same library. |
| Manage media for CMS pages | Open `/?action=files`. These uploads live under `public/global/files/` and can appear on public pages. Upload private documents through the cloud browser. |
| Inspect site logs | Open `/?action=logs` and choose a log file. Native PHP-FPM errors are also written to `var/log/php-error.log`. |

To restore the supplied landing page, follow the backup and import steps in [operations](operations.md#cms-landing-page). For its layout and assets, see [themes](Themes.md). The [admin controller](../public/app/controllers/cAdmin.php) implements the CMS management API under `/ohcrud/admin/`.
