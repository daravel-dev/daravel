### Added

- `Http.withoutRedirecting()` and `PendingRequest.withoutRedirecting()`, as Laravel's: a redirect is returned as the response (its status and `Location`) instead of being followed, for a URL whose answer must come from that host. By default up to five redirects of a `GET` or `HEAD`, and the 303 of a `POST`, are still followed.
