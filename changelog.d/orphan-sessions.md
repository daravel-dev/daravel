### Changed

- The messages about ending the database sessions of a killed worker (the server's supervisor and Horizon) name the connection, the worker and the session's number. They held the whole id, with the database user on MySQL and MariaDB, and, behind a pooler, the `application_name` of another application on PostgreSQL (#981).

### Fixed

- PostgreSQL: with an `applicationName` that is not plain ASCII (`PostgresDriver(applicationName: 'café')`), no session of a killed worker was ended, and nothing said so: the server rewrites such a name, so it was never the one set. Each such character is a `?` in the name the server shows now (#981).
