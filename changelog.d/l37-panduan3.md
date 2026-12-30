### Added

- `dartisan db:restore --if-replica-exists` ends with exit code 0 when nothing was replicated yet, as Litestream's option of that name does, so that `db:restore --disk=s3 --if-missing --if-replica-exists` is a start command for the first deploy too. Without it an empty replica stays an error.

### Changed

- A route that returns a model collection (`Post.all()`, `….get()`) writes the JSON of its models directly, as a list and a paginator of models do, without the map of each model first: the same bytes, in about 0.6 of the time for 100 models.

### Upgrade notes

- `SetLocaleMiddleware` no longer puts the locale into `request.attributes['locale']`: read `App.locale`. One that your own code puts there after the middleware still decides for the validation messages of that request; the middleware takes away one from before.

### Fixed

- `App.setLocale()` after `SetLocaleMiddleware` (the language in the user's profile, say) changed `trans()` but not the validation messages, which stayed in the language of `?lang=` or `Accept-Language`.
- A validation message for a locale that has no line of its own (`fr`, say) takes the application's line of `APP_FALLBACK_LOCALE` (`lang/en/validation.php`), as in Laravel, where it took Daravel's bundled English one.
- `dartisan client:flutter --state=…`: the providers, cubits and blocs left out each `map` field that a route declares, so they did not compile when it is required and could not send it when it is not. Only the untyped `body` and `query` are left out now.
- `daravel_log_viewer`: the Delete button was refused with a 419 in an application with sessions, as it did not send the CSRF token.
- `daravel_log_viewer`: `DELETE /log-viewer/api/files` without a `file` deleted the newest log file. It is a 404 now.
- `dartisan db:restore` makes the folder of the database when a new disk does not have it yet, where it ended with a `PathNotFoundException`.
