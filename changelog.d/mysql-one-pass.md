### Changed

- MySQL and MariaDB: a query costs less CPU. The client handles all the packets of a read in one synchronous pass instead of making a call and a future for each, a row included; reads each row where it lies in the received bytes, with integers, `float` and `double` values as numbers instead of a text parsed again; and takes an idle connection and sends a query without waiting for futures that are already complete. Rows, types, errors, timeouts, transactions, streaming and TLS are as before (#750).
- PostgreSQL: a date read takes its moment as it is instead of working out its calendar fields twice (#750).

### Fixed

- MySQL and MariaDB: a reply announcing more than 65,535 columns, or a value that goes on past 1 GiB over split packets, ends the connection with an error. The client collected packets without end; only a broken or hostile server sends either (#750).
