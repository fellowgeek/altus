# Landing page and cloud themes

The landing page and the signed-in file browser use different templates. Choose the one that owns the screen you want to change.

| Screen | Template | How it is rendered |
| --- | --- | --- |
| Public landing page at `/` | [altus-site](../public/themes/altus-site/index.html) | The CMS inserts content from SQLite into the selected theme and layout. |
| File browser at `/cloud/` | [altus](../public/themes/altus/index.html) | The cloud controller serves the app shell and injects the current session state. |
| CMS editor, tables, and logs | [admin](../public/themes/admin) | The CMS chooses a layout for the requested admin action. |
| iPhone and iPad | [shared mobile interface](../clients/mobile-shared/www) | Xcode packages the mobile assets and iOS bridge in the app. |
| Android | [shared mobile interface](../clients/mobile-shared/www) and [Android overrides](../clients/android/app/src/main/assets) | Gradle packages the mobile assets and Android bridge in the app. |

## Change the public page

To change text or images on a running site, sign in as an administrator and open `/?action=edit`. The `Pages` row selects the theme and layout. The supplied settings default to theme `altus-site` and layout `index`. To change the HTML around the content, edit the theme’s `index.html`. The [landing page seed](../private/cms/landing.html) supplies the initial content for new Ubuntu installs. [CMS administration](Admin.md) · [Reinstall the seed](operations.md#cms-landing-page)

The CMS replaces `{{CMS:TITLE}}` and `{{CMS:CONTENT}}` with the page title and rendered body, and processes asset tags such as `{{CMS:STYLESHEET}}` and `{{CMS:JAVASCRIPT}}`. Keep theme assets alongside their layout. [CMS rendering](../public/app/controllers/cCMS.php)

## Change the file browser

The browser uses semantic HTML, plain JavaScript, and CSS custom properties for its light and dark themes. The cloud controller adds file modification times to the main CSS and JavaScript URLs so a new version is fetched after an edit. [Cloud shell controller](../public/app/controllers/cApp.php) · [Design system](../DESIGN.md) · [Product conventions](../PRODUCT.md)
