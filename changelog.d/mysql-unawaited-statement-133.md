### Fixed

- MySQL and MariaDB: a transaction whose body returned without waiting for a statement reported success although that statement failed, and kept the others. It now rolls everything back and throws the error, and the statements that still waited behind the failed one are not sent.
- MySQL and MariaDB: a statement given to the executor of a driver's `transaction` after its body had returned ran on its own, after the `COMMIT`. It throws a `MySQLClientException`.

### Upgrade notes

- Breaking: on MySQL and MariaDB, a transaction fails when a statement its body started and did not wait for fails after the body has returned. Before, it committed the other statements, and only the future nobody waited for had the error. To keep the others, `await` that statement in the body and catch its error there: an error the body waited for and caught does not end the transaction.
