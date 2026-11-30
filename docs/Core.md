# Core response and session helpers

The router and database classes inherit response formatting, session handling, logging, and caching from [Core](../public/ohcrud/Core.php).

## Return JSON from a controller

Select the output type, assign the response data, then call `output()`. The framework adds the `success` flag and `errors` list to the JSON response.

```php
$this->setOutputType(\ohCRUD\Core::OUTPUT_JSON);
$this->data = ['files' => $files];
$this->output();
```

Use `includeOutputHeader($header)` to add a header and `outputStatusCode` to set the HTTP status. On failure, `error($message, $status)` records the message, sets the status, and marks the response unsuccessful. Call `output()` and return from the handler. [Cloud file controller](../public/app/controllers/cCloudFiles.php)

## Sessions, logs, and cache

| Task | Methods |
| --- | --- |
| Read and update session state | `getSession`, `setSession`, `unsetSession` |
| Rotate the session ID or end a session | `regenerateSession`, `clearSession` |
| Generate or check the session’s CSRF token | `CSRF`, `checkCSRF` |
| Record a message with context | `log($level, $message, $context)` |
| Cache a value when caching is enabled in settings | `setCache`, `getCache`, `unsetCache` |

For the order in which clients obtain a cookie and CSRF token, see [cloud API sign-in](development.md#sign-in-and-make-a-request).
