# Routing a request

The [route table](../public/routes.php) maps a URL prefix to a controller. The [router](../public/ohcrud/Router.php) matches exact routes, named actions, and item paths, then passes parsed input to the selected method.

| Request | Controller method | Input |
| --- | --- | --- |
| `GET /api/v1/folders?parent_id=0` | `cFolders::get` | The query selects the parent folder. |
| `PUT /api/v1/files/42` | `cCloudFiles::put` | The item ID arrives as `$request->id` and JSON fields as `$request->payload`. |
| `GET /api/v1/files/42/download` | `cCloudFiles::download` | The named action delegates to the streaming controller. |

A controller’s `$permissions` map sets the allowed level for the object and its actions. A signed-in account qualifies when its numeric level is less than or equal to the configured level. Cloud access uses level 2 and CMS administration uses level 1. The public sign-in endpoints explicitly allow anonymous requests.

Cloud controllers declare allowed HTTP verbs in `$httpMethods`. Cookie-authenticated mutations also require the current CSRF token. The supplied route configuration has an empty cross-origin allowlist. [Authentication flow](development.md#sign-in-and-make-a-request) · [Framework overview](DOCUMENTATION.md)
