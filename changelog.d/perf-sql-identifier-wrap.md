### Changed

- The query builder quotes simple table and column names without parsing aliases or splitting them into components. SQLite, PostgreSQL, MySQL and MariaDB keep the same identifier rules and quoting.
