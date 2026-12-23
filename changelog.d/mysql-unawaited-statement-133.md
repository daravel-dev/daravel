### Fixed

- MySQL and MariaDB: a transaction whose body returned without waiting for a statement reported success although that statement failed, and kept the others. It now rolls everything back and throws the error, and the statements that still waited behind the failed one are not sent.
- MySQL and MariaDB: a statement given to the executor of a driver's `transaction` after its body had returned ran on its own, after the `COMMIT`. It throws a `MySQLClientException`.
- MySQL and MariaDB, with `HTTP_CANCEL_ON_TIMEOUT=enforce`: a statement that a handler left running was stopped at the request's time limit although the request had answered in time. It now runs on, up to the query timeout.

### Upgrade notes

- Breaking: on MySQL and MariaDB, a transaction fails when a statement its body started and did not wait for fails after the body has returned. Before, it committed the other statements, and only the future nobody waited for had the error. To keep the others, `await` that statement in the body and catch its error there: an error the body waited for and caught does not end the transaction.
- Breaking: on MySQL and MariaDB, the executor that a driver's own `transaction` gives its body is refused after the body has returned (`MySQLClientException`), from a timer for example. Before, such a statement ran outside the transaction. Send it to the driver itself, or `await` it in the body. `DB.transaction` refused it already.
