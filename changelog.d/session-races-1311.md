### Fixed

- `daravel_session`, `SESSION_DRIVER=file`: two requests of one session at the same time no longer empty it. A request that read the file while another one wrote it found it empty, and saved an empty session over it: the user was logged out and what the session held was gone. The session is now written to a file beside it, which is renamed over it with the same mode and owner. The sweep takes such a file only when its process died an hour ago or more. A Laravel application, or a server of an earlier version on the same directory, still writes in place.
- `daravel_session`: a session that another request moves while a route logs out ends as well, also with several guards.
- In a test (`refreshDatabase`, `db.rollbackAfter`), an after-commit callback that waits for work its transaction started, where that work registers an after-commit callback with a query, no longer hangs.
- Guide, "A session that ends while a request runs": why a login, a logout and `regenerate(destroy: true)` belong outside `DB.transaction` when sessions are kept in the database.
