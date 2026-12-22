### Changed

- `Response.back` follows its `previous:` URL (after a failed validation, the session's previous URL) only when it is a path of this site or a URL of its origin, as it does the `Referer`, and goes to `fallback` otherwise.

### Upgrade notes

- `Response.back(request, previous: 'https://another-site.example/')` goes to `fallback` now: use `Response.redirect` for a URL of another site. So does a relative URL without a leading `/` (`previous: 'dashboard'`): write `/dashboard`.
