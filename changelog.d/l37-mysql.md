### Fixed

- MySQL and MariaDB: a query outside a transaction that has to wait for a connection of the pool keeps the values it was called with. It read the list of its bindings once a connection was free: a caller that reused the list, or cleared it, had an update of one row run on another, or run twice, and both calls reported success.
