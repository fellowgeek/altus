# The ohCRUD framework in Altus

Altus uses ohCRUD to route requests, authenticate accounts, query SQLite, and render the public landing page. The default configuration for a new server lives in the [Ubuntu settings sample](../public/settings.sample.php) and the [Docker development sample](../public/settings.docker.sample.php). Use the [Altus install guide](install.md) to create the settings and database as a pair.

## Request handling

| Component | Responsibility |
| --- | --- |
| [Router](Router.md) | Resolves URLs and HTTP methods, checks request origin, permissions, and CSRF tokens, then invokes a controller. |
| [Core](Core.md) | Formats responses, manages sessions, and supplies error handling, logging, and caching. |
| [DB](DB.md) | Runs parameterized queries through PDO and exposes results and errors to controllers. |
| [Users](Users.md) | Verifies passwords, handles two-factor challenges, and authenticates account tokens. |

The cloud API is mounted at `/api/v1/`. CMS and admin APIs use the separate `/ohcrud/` prefix configured in the settings samples. The [route table](../public/routes.php) also selects the CMS as the default page handler. [Cloud API examples](development.md)

## Site content and configuration

`public/settings.php` selects the SQLite database, storage directory, installation secret, logging options, and default CMS theme. Preserve it with the database when moving a server. The native installer creates the initial schema and accounts. Docker development settings enable schema creation on demand. [Backups and migration](operations.md)

The CMS stores landing-page content in SQLite and renders it with an HTML layout. An administrator can edit the page, manage accounts, and inspect logs. The cloud file browser has its own shell and uses the API for file operations. [Admin guide](Admin.md) · [Theme layouts](Themes.md) · [Cloud architecture](../ARCHITECTURE.md)
