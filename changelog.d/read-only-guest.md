### Fixed

- `daravel_session`: with `APP_DEBUG=true`, a browser that asked for a page with `session.read` and `auth` as a guest got a `500` instead of the login page, because the URL to come back to was written to the read-only session. Outside debug mode it logged a warning. No URL is kept for such a page now.
