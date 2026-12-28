### Fixed

- MySQL and MariaDB, with shared reads (`DB_MYSQL_SHARED_READS`): a read that has to run once more, as another in its batch was stopped, waits for its connection no longer than its own request or job may take. It looked only at `DB_QUERY_TIMEOUT` there, and heard that its time was up when the read in front of it had ended.
