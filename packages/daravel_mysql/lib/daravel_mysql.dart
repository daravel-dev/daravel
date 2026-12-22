/// MySQL and MariaDB driver for Daravel (ADR-019).
///
/// ```dart
/// Application.configure(basePath: '.')
///     .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
///     .withDatabaseDriver('mariadb', MySqlDriver.fromConfig)
/// ```
///
/// The wire-protocol client is mysql_dart 4.0.1, vendored into this package
/// (`lib/src/wire/`, not public). Its exceptions are exported here: a
/// server's error, the `previous` of the `QueryException` a query throws, is
/// a [MySQLServerException] with the server's [MySQLServerException.errorCode].
library;

export 'src/mysql_driver.dart';
export 'src/wire/exception.dart'
    show
        MySQLClientException,
        MySQLException,
        MySQLProtocolException,
        MySQLServerException;
