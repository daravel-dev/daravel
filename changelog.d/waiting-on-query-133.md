### Fixed

- `HTTP_CANCEL_ON_TIMEOUT=enforce`: a request timeout that the database driver found out first, by stopping the query at that moment, was logged and counted with `waiting_on` `handler`. It is `query` now, with the name of the connection.
