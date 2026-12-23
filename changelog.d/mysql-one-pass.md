### Changed

- MySQL and MariaDB: a query costs less CPU. The client handles all the packets of a read in one pass, reads numbers without a text in between, and sends a query at once on an idle connection. The pass leaves rows, types, errors, transactions, streaming and TLS as they were; what 1.32 changes there has notes of its own, and for timeouts see the upgrade note (#750).
- PostgreSQL: a date read takes its moment as it is instead of working out its calendar fields twice (#750).

### Fixed

- MySQL and MariaDB: a reply announcing more than 65,535 columns, or a value that goes on past 1 GiB over split packets, ends the connection with an error. The client went on collecting packets (#750).

### Upgrade notes

- Breaking: MySQL and MariaDB with `HTTP_CANCEL_ON_TIMEOUT=enforce` (new projects have it): a query that a handler starts and does not wait for before it answers can now be stopped at the request's timeout, and nothing in the handler sees its `QueryException`. On a free connection a statement without bindings that this connection has run before is sent at once, before the answer, and a query begun before the answer keeps the time of the request; it used to be sent just after the answer, and ran to its end. Await such a query, or start it in `request.defer`, a queued job or `CancellationToken.uncancellable`: see [Operations](docs/guide/operations.md#requests-past-their-timeout).
