### Fixed

- PostgreSQL: a query or write whose time is up (`DB_QUERY_TIMEOUT`, `timeout:`) is not sent a second time. When the server refused a kept statement because a table had changed, and the refusal was read just after the timeout, the statement was prepared again and ran all the same, once and late. Since 1.33.0.
