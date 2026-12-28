### Fixed

- MySQL and MariaDB, with shared reads (`DB_MYSQL_SHARED_READS`): a read that has to run once more, as another in its batch was stopped, waits for its connection no longer than its own request or job may take. It looked only at `DB_QUERY_TIMEOUT` there, and heard that its time was up when the read in front of it had ended.
- SQLite: `Schema.getColumns` says that a primary key has `autoIncrement` only when `AUTOINCREMENT` stands in the `CREATE TABLE` as a keyword. A default, a `CHECK`, a comment or the name of another column with that word in it made an ordinary key look like one, to `dartisan schema:diff` too (#967).
