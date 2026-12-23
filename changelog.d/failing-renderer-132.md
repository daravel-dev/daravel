### Added

- The guide has an error page to copy ([An error page of your own](https://github.com/daravel-dev/daravel/blob/main/docs/guide/responses.md)): one renderer for every error, which is still shown while the session store is down and leaves a full pool and an unreachable cache a 503.

### Changed

- The 503 of a session, a denylist or anything else asked for through `ServiceUnavailableHttpException.guard` carries its `Retry-After` in the exception's `headers`, so a renderer that passes `error.headers` on sends it. The default answer has it for every such exception with a `cause` now, also when that is not an unreachable cache or a full pool (a database that refuses connections while the user of a session is read).

### Upgrade notes

- Breaking: what a renderer registered with `withExceptions` throws is no longer answered in place of the first error: a `ServiceUnavailableHttpException`, an exception with a renderer of its own, or a full pool the renderer met (a 503 before). The client gets the default answer to the first error, a 500 for an exception of your own. Return a response, or call `abort(503)`. One that throws with `abort`, an `HttpException` below 500 or a `ValidationException` answers with that, as before, once: when the renderer of that one throws too, the first error is answered.

### Fixed

- An error page that fails itself (its layout reads the session while Redis is down, say) no longer costs the answer: the client gets the status and the headers of the first error, `Retry-After` included, as JSON or, for a browser, as a short HTML page, where it got a bare 500 with `{"message": "Server Error"}`. The second error is reported to the reporters and logged once a second at most, and is in no answer; the renderer runs once for a request, where it ran again in every layer of middleware.
