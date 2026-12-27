### Added

- `Request.wantsJson`, as Laravel's `$request->wantsJson()`: whether the type that `Accept` prefers is JSON.

### Changed

- `Request.expectsJson` asks for the type the client prefers, by `q` and then by order, as Laravel does: `Accept: application/json;q=0.1, text/html` gets HTML, the redirect to the login page and the form with its errors. It was true for JSON anywhere in the header. A PJAX request (`X-PJAX`) that takes any type no longer expects JSON either. All questions about `Accept` read it with one parser, which knows quotes, several lines and `q`.

### Upgrade notes

- A client that names JSON after another type of the same or a higher `q` (`Accept: text/html, application/json`, `text/event-stream, application/json`) gets what a browser gets: an HTML error page in debug mode, a redirect for a guest or an invalid form. Let it name `application/json` first. A client that sends only `application/json`, or names it first without a lower `q`, sees no change. `Request.acceptsHtml` still asks whether HTML is named, and stays false for `*/*`, unlike Laravel's.
