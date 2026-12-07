# Altus contributor and agent guide

Start with the [project README](README.md) for installation, first use, and client guides. The [architecture guide](ARCHITECTURE.md) explains the shared library and identifies the code responsible for browser requests, disk operations, and client synchronization. Keep repository links and examples portable by using relative project paths.

## Project memory

Use the MCP Memory server with the current checkout as the project root and namespace `default`. At the start of a session, read `system/last_memory`. Before substantial changes, search or retrieve relevant records, including `altus/architecture/core` and `altus/guides/codebase_map`. Update the checkpoint at milestones and store significant features or architectural findings when completing work. Check historical notes against the current implementation.

## Filesystem and database changes

- Preserve the on-disk names and folder hierarchy under `storage/`. All accounts with cloud access share one library. Keep creator metadata separate from decisions about who can see an item.
- Reuse the models’ path normalization and `PATH_HASH` helpers. Account for case-insensitive filesystems when checking names, moving folders, or comparing paths. Keep case-insensitive name sorting consistent with the existing queries.
- Keep filesystem changes, SQLite metadata, descendant paths, and the desktop change journal consistent. Account for existing and inactive records, conflicts, and interrupted writes.
- For schema changes, update initialization and the migration path for existing databases. Check both a fresh install and an existing library. Add indexes for new query patterns as needed.

## HTTP changes

- Register routes in [public/routes.php](public/routes.php). Declare controller and method permissions and permitted HTTP verbs. Use the framework’s current session identity and CSRF handling. Follow the existing JSON response convention for API requests.
- Validate all client-provided names, IDs, and physical paths. Keep direct Nginx access to storage blocked in both server configurations. Serve cloud previews and downloads through the authenticated streaming controller.
- Check server changes against the web, Mac, Linux, and iOS clients. The [cloud API and test guide](docs/development.md) covers request formats, desktop inventory, and verification commands.

## Web interface changes

Consult the Impeccable skill, [design system](DESIGN.md), and [product conventions](PRODUCT.md) before changing UI components, styles, or interactions.

- Use semantic HTML, vanilla CSS and JavaScript, and the existing Material Symbols icon set. Keep the web interface free of third-party UI frameworks.
- Edit the [cloud shell](public/themes/altus/index.html), [CSS](public/themes/altus/assets/css/altus.css), and [JavaScript](public/themes/altus/assets/js/altus.js) together as needed. Edit the iOS and Android interface in [clients/mobile-shared/www](clients/mobile-shared/www). Xcode and the [Android build](clients/android/app/build.gradle) package those assets with their platform bridges.
- Update cache-buster query parameters when changing CSS or JavaScript. The server also stamps the main web assets using their modification times.
- Verify light and dark themes, the responsive navigation, and touch targets of at least 48 × 48 CSS pixels on mobile viewports below 768 pixels.

## Publish the GitHub Pages website

Update the relevant repository guides and the public website for every new client and every feature that needs public web content.

Edit the public project website in [www/](www/) on `main`. GitHub Pages serves the root of `gh-pages`. After committing and pushing website changes to `main`, publish the contents of `www/` from the repository root:

```sh
git fetch origin main gh-pages &&
pages_commit=$(git subtree split --prefix=www origin/main) &&
git push origin "${pages_commit}:refs/heads/gh-pages"
```

The push preserves the existing Pages history. If Git rejects it as a non-fast-forward, inspect the branch divergence before retrying. Verify that the published tree matches the source, then check the updated page on the live site after deployment:

```sh
git fetch origin gh-pages &&
git diff --exit-code origin/main:www origin/gh-pages
```

## Local verification

Use the [installation instructions](docs/install.md) for a fresh checkout. Run the [server tests](docs/development.md#server-tests) against their disposable fixtures and the relevant [Linux](docs/development.md#linux-client-builds-and-tests) or [Apple client checks](docs/development.md#apple-client-builds-and-tests). Protect the operator’s live database, settings, and storage during testing.
