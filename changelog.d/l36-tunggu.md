### Changed

- PostgreSQL (both clients) and MySQL/MariaDB: work that is cancelled while it waits for a connection of the pool (a request past its timeout with `HTTP_CANCEL_ON_TIMEOUT=enforce`, a job past its own, any `CancellationToken`) leaves the queue at once with its `OperationCancelledException`. It used to stand there until its turn, take the connection and give it back unused. A connection that was being opened for it goes to the next one that waits, or into the pool (issue #157).
