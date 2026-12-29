### Fixed

- MySQL and MariaDB: a query outside a transaction that has to wait for a connection of the pool keeps the values it was called with. It read the list of its bindings once a connection was free: a caller that reused the list, or cleared it, had an update of one row run on another, or run twice, and both calls reported success.
- MySQL and MariaDB: closing a connection (`app.shutdown()`, a worker that ends) also ends a statement the server never answers, once the time to finish (`DB_QUERY_TIMEOUT`, or 30 seconds) is up. Its connection stayed open and its caller waited for ever, as did those that waited for a connection.
- MySQL and MariaDB: requests that gave up waiting for a connection of the pool (`PoolExhaustedException`) are let go at once. Each stayed in memory, with all that belonged to it, until some connection was free again: for as long as a long transaction held the last one, the process grew with every request.
