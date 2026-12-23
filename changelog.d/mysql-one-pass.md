### Changed

- MySQL and MariaDB: a query costs less CPU. The client handles all the packets of a read in one synchronous pass instead of making a call and a future for each, a row included; reads each row where it lies in the received bytes, with integers, `float` and `double` values as numbers instead of a text parsed again; and takes an idle connection and sends a query without waiting for futures that are already complete. Rows, types, errors, transactions, streaming and TLS are as before; for timeouts see the upgrade note (#750).
- PostgreSQL: a date read takes its moment as it is instead of working out its calendar fields twice (#750).

### Fixed

- MySQL and MariaDB: a reply announcing more than 65,535 columns, or a value that goes on past 1 GiB over split packets, ends the connection with an error. The client collected packets without end; only a broken or hostile server sends either (#750).

### Upgrade notes

- Breaking: MySQL and MariaDB with `HTTP_CANCEL_ON_TIMEOUT=enforce` (new projects have it): a query that a handler starts, does not await and answers without waiting for is stopped at the request's timeout, with a `QueryException` that nothing in the handler hears. On a free connection it is now sent at once, before the answer, and a query begun before the answer keeps the time of the request; it used to be sent just after the answer, and ran to its end. Await such a query, or start it in `request.defer`, a queued job or `CancellationToken.uncancellable`: see [Operations](docs/guide/operations.md#requests-past-their-timeout).
