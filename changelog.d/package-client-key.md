### Fixed

- With `DB_PGSQL_CLIENT=package`, the id that an insert gives back for a key of a date, time or network type is what a select of that column gives (a `DatabaseDateTime`, a text), where it was the package's own value.
