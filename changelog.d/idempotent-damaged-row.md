### Fixed

- `.idempotent()` on a `database` store: a row whose value is damaged no longer lets every repeat run the handler until its time ends. The next answer takes its place, and the repeats after that get it.
