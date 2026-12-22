### Fixed

- MySQL and MariaDB with `statement_timeout_mode: client`: a query past `DB_QUERY_TIMEOUT` is killed only on the server that runs it. Behind a load balancer or a proxy the second connection can reach another server, where the same number is another client's query; the connection is now closed instead (#845).
