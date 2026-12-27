### Fixed

- PostgreSQL with `quote_all_identifiers = on`, set for a server, a database or a role: `Schema.getColumns` says `autoIncrement` for a `serial` column again, whose sequence `dartisan db:transfer` then moves past the ids it has copied, and gives a type without quotes (`text`, not `"text"`). A migration that changes the values of an `enumeration()` replaces its check there: the old one stayed beside the new one and refused a new value.
