### Fixed

- MySQL and MariaDB: callers that wait for a connection of a full pool get one in the order in which they asked, also when connections are closed after use or cannot be opened. Some went to the end of the queue again and again, and under steady load failed with `PoolExhaustedException` while others waited milliseconds.
