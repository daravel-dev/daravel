### Added

- `Http.withoutRedirecting()` and `PendingRequest.withoutRedirecting()`, as Laravel's: a redirect is returned as the response (its status and `Location`) instead of being followed, for a URL whose answer must come from that host. By default a `GET` or `HEAD` still follows up to five redirects.
