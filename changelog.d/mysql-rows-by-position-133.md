### Changed

- MySQL and MariaDB: a query costs less CPU again. The client compares the columns of a result with those of the last execution instead of reading them anew, and a page of models takes its rows as the bytes that came: a value is made when somebody reads it, and JSON is written from the bytes. A query makes one future and no timer, a connection has one timer for all of them, and a free connection is taken without waiting. Values, types and errors are the same.
