### Added

- A handler of an `.idempotent()` route that never ends gives its key back: it extends its lock for 30 times `lockFor:` (15 minutes by default), or for the timeout of the request when that is longer. After that a repeat runs beside it, and the log says so. Raise `lockFor:` for a handler that needs longer.
