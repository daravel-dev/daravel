import 'dart:async';
import 'dart:collection';
import 'dart:convert' show utf8;
import 'dart:math' show Random, max, min;
import 'dart:io'
    show InternetAddress, InternetAddressType, SecurityContext, stderr;
import 'dart:typed_data' show Uint8List;

import 'package:daravel/daravel.dart';
import 'package:daravel/database_driver.dart';
// ignore: implementation_imports
import 'package:daravel/src/database/query_executor.dart';
import 'package:meta/meta.dart' show internal;

import 'bindings.dart';
import 'mysql_plain_read.dart';
import 'mysql_rows.dart';
import 'wire/exception.dart';
import 'wire/mysql_dart.dart' as my;
import 'wire/src/mysql_protocol/mysql_packet.dart' show sha1;

/// MySQL and MariaDB driver (ADR-019), on the pure Dart `mysql_dart` client
/// (4.0.1, vendored into this package since 1.29.0).
///
/// Register it in `bootstrap/app.dart`:
///
/// ```dart
/// Application.configure(basePath: '.')
///     .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
///     .withDatabaseDriver('mariadb', MySqlDriver.fromConfig)
/// ```
///
/// Queries with bindings run as server-side prepared statements (cached per
/// connection), so values never reach the SQL text. Values are read as
/// Laravel reads them: dates and times as `Y-m-d H:i:s` strings, which the
/// ORM parses as UTC. Daravel writes them as UTC too, so every connection
/// sets the session time zone to `+00:00` ([defaultSessionTimeZone]), or to
/// `DB_TIMEZONE` when that is set ([sessionTimeZone]): a `TIMESTAMP` then
/// holds the instant that was written, whatever the server's own zone is.
/// A session that is not at UTC although `DB_TIMEZONE` is not set (an init
/// command moved it) is warned about when the pool opens
/// ([sessionOffsetWarning]).
///
/// Pool connections opened on demand: the first connection is opened
/// detached (`DatabaseManager`, Review #149), but a further connection the
/// pool opens under load is opened by the query that needed it, in that
/// query's zone (a request's, a job's). The driver touches neither the
/// container nor the log on that path, so no request scope or `request_id`
/// is kept by the connection; an error its socket raises later that the
/// client package leaves unhandled would reach that zone's error handler.
final class MySqlDriver
    implements
        PoolReportingDriver,
        PoolWaitTeller,
        SessionTerminatingDriver,
        AdvisoryLockingDriver,
        RetryableErrors,
        QueryErrors,
        UnreachableErrors,
        MissingTableErrors,
        DataExceptionErrors,
        RefusedValueErrors,
        ColumnSelect,
        // ignore: invalid_use_of_internal_member
        EndsQueries,
        UnpreparedExecutor {
  /// A pooled MySQL or MariaDB connection; usually made by
  /// [MySqlDriver.fromConfig] from the `DB_*` settings.
  MySqlDriver({
    required this.host,
    required this.database,
    this.port = 3306,
    this.unixSocket,
    this.username,
    this.password,
    this.name = 'mysql',
    this.maxConnections = 10,
    this.secure = false,
    this.verifyServerCertificate = true,
    this.securityContext,
    this.sslCa,
    String? serverPublicKey,
    this.allowPublicKeyRetrieval,
    this.collation = 'utf8mb4_unicode_ci',
    this.timeZone,
    this.connectTimeout = const Duration(seconds: 10),
    this.queryTimeout = const Duration(seconds: 30),
    this.strict,
    this.modes,
    this.isolationLevel,
    this.initCommands = const [],
    this.onConnectionOpen,
    this.idleTransactionTimeout,
    this.dialect = SqlDialect.mysql,
    this.statementTimeoutMode = StatementTimeoutMode.server,
    this.onWarning,
    this.statementCacheSize = defaultStatementCacheSize,
    this.sharedReads = 0,
    this.metrics,
  }) : // The rules of DB_MYSQL_SERVER_PUBLIC_KEY, for a key given here too,
       // and its block alone kept, as the client is to read it.
       serverPublicKey = serverPublicKey == null
           ? null
           : DatabaseConfig.serverPublicKeyPem(
               serverPublicKey,
               connection: name,
             ) {
    if (statementCacheSize < 1) {
      throw ArgumentError.value(
        statementCacheSize,
        'statementCacheSize',
        'must be at least 1',
      );
    }
  }

  /// Builds the driver from a connection of `config/database` (`DB_*`).
  ///
  /// `unix_socket` (`DB_SOCKET`, as in Laravel) sets [unixSocket].
  /// TLS follows `DB_SSLMODE` as [sslOptions] reads it, with the CA of
  /// `DB_SSLROOTCERT` (or Laravel's `MYSQL_ATTR_SSL_CA`). A CA alone asks no
  /// TLS of a Unix socket, which never leaves the machine. Without TLS the
  /// client may fetch the server's RSA key, which MySQL 8's default
  /// `caching_sha2_password` needs on a first login. An unknown
  /// `DB_SSLMODE` is reported once, at boot, through [onWarning] (standard
  /// error by default). `statement_cache_size` (`DB_STATEMENT_CACHE_SIZE`)
  /// sets [statementCacheSize]; a value that is not a whole number of at
  /// least 1 throws a [ConfigException]. `init_commands`
  /// (`DB_INIT_COMMANDS`, Laravel's `PDO::MYSQL_ATTR_INIT_COMMAND`) sets
  /// [initCommands]: a list of statements, or a string of statements
  /// separated by `;`. `server_public_key` (`DB_MYSQL_SERVER_PUBLIC_KEY`,
  /// a PEM file) sets [serverPublicKey] and `public_key_retrieval`
  /// (`DB_MYSQL_PUBLIC_KEY_RETRIEVAL`) sets [allowPublicKeyRetrieval]; a
  /// file that holds no RSA public key, or a value that is not a boolean,
  /// throws a [ConfigException]. The counters go to the application's
  /// metrics ([metrics]) when an application is running.
  factory MySqlDriver.fromConfig(
    String name,
    ConnectionConfig connection, {
    void Function(String message)? onWarning,
  }) {
    final ca = switch (connection.options['sslrootcert']) {
      final String path when path.isNotEmpty => path,
      _ => null,
    };
    final unixSocket = connection.unixSocket;
    final sslmode = '${connection.options['sslmode'] ?? ''}'.trim();
    final ssl = sslOptions(
      sslmode.isEmpty && unixSocket != null
          ? 'disable'
          : connection.options['sslmode'],
      ca: ca,
    );
    if (ssl.warning case final warning?) {
      final void Function(String) warn = onWarning ?? stderr.writeln;
      warn('[$name] $warning');
    }
    return MySqlDriver(
        name: name,
        dialect: connection.driver == 'mariadb'
            ? SqlDialect.mariadb
            : SqlDialect.mysql,
        host: connection.host ?? '127.0.0.1',
        port: connection.port ?? 3306,
        unixSocket: unixSocket,
        database: connection.database,
        username: connection.username,
        password: connection.password,
        maxConnections:
            DatabaseConfig.poolSizeOption(
              connection.options['pool'],
              connection: name,
            ) ??
            10,
        secure: ssl.secure,
        verifyServerCertificate: ssl.verify,
        sslCa: ca,
        serverPublicKey: DatabaseConfig.serverPublicKeyOption(
          connection.options['server_public_key'],
          connection: name,
        ),
        allowPublicKeyRetrieval: DatabaseConfig.publicKeyRetrievalOption(
          connection.options['public_key_retrieval'],
          connection: name,
        ),
        onWarning: onWarning,
        collation:
            (connection.options['collation'] as String?) ??
            'utf8mb4_unicode_ci',
        timeZone: timeZoneOption(connection.options['timezone']),
        connectTimeout:
            PostgresDriver.timeoutOption(
              connection.options['connect_timeout'],
              const Duration(seconds: 10),
            ) ??
            PostgresDriver.noTimeout,
        queryTimeout: PostgresDriver.timeoutOption(
          connection.options['query_timeout'],
          const Duration(seconds: 30),
        ),
        strict: switch (connection.options['strict']) {
          final bool value => value,
          'true' || '1' => true,
          'false' || '0' => false,
          _ => null,
        },
        modes: switch (connection.options['modes']) {
          final List<Object?> list => [for (final m in list) '$m'],
          final String text when text.trim().isNotEmpty => [
            for (final m in text.split(',')) m.trim(),
          ],
          _ => null,
        },
        isolationLevel: connection.options['isolation_level'] as String?,
        initCommands: switch (connection.options['init_commands']) {
          null => const [],
          // A list as given, so that a statement may hold a `;`.
          final List<Object?> list => [
            for (final command in list)
              if ('${command ?? ''}'.trim() case final sql when sql.isNotEmpty)
                sql,
          ],
          final Object text => [
            for (final command in '$text'.split(';'))
              if (command.trim() case final sql when sql.isNotEmpty) sql,
          ],
        },
        idleTransactionTimeout: PostgresDriver.idleTransactionTimeoutOption(
          connection.options['idle_transaction_timeout'],
        ),
        statementTimeoutMode:
            switch (connection.options['statement_timeout_mode']) {
              'client' => StatementTimeoutMode.client,
              _ => StatementTimeoutMode.server,
            },
        statementCacheSize:
            DatabaseConfig.statementCacheSizeOption(
              connection.options['statement_cache_size'],
              connection: name,
            ) ??
            defaultStatementCacheSize,
        sharedReads: DatabaseConfig.mysqlSharedReadsOption(
          connection.options['shared_reads'],
          connection: name,
          orElse: DatabaseConfig.defaultSharedReads(
            Container.currentOrNull?.tryMake<Env>(),
            setting: 'DB_MYSQL_SHARED_READS',
          ),
        ),
        metrics: Container.currentOrNull?.tryMake<AppMetrics>()?.registry,
      )
      .._sharesByDefault = '${connection.options['shared_reads'] ?? ''}'
          .trim()
          .isEmpty;
  }

  /// The prepared statements each pooled connection keeps
  /// (`DB_STATEMENT_CACHE_SIZE`, [defaultStatementCacheSize] by default).
  ///
  /// A query with bindings runs as a server-side prepared statement, which
  /// the connection keeps for the next query of the same SQL text; past
  /// this many, the least recently used one is closed, and its SQL is
  /// prepared again when it comes back. More keeps more of a hot path
  /// prepared, but each statement kept is held by the server, and every
  /// connection of every process and instance shares the server's
  /// `max_prepared_stmt_count` (16382 by default): the pool warns when it
  /// alone could hold more than a quarter of it ([statementLimitWarning]).
  /// One that has been kept for a minute is prepared again, for MySQL does
  /// not say when another process has changed the type of a column. A prepare
  /// the server refuses at that limit (error 1461) closes the least recently
  /// used half of the connection's statements and is tried
  /// once more.
  final int statementCacheSize;

  /// [statementCacheSize] when none is configured: 32, the vendored
  /// client's own default, so connections keep what they kept before
  /// 1.29.0. A larger default would multiply the statements the server
  /// holds by every connection of every process.
  static const int defaultStatementCacheSize = 32;

  /// How many short reads may go out together on one connection
  /// (`DB_MYSQL_SHARED_READS`), when every connection of the pool is taken.
  /// Less than 2, the default, gives each query a connection to itself.
  ///
  /// All of them get their results when the last has answered. One that takes
  /// over 50 milliseconds while another connection gets on is stopped, which
  /// undoes it, and runs once more, alone. All fail when the connection is
  /// lost: then none is sent again. Shared is only what
  /// looks harmless: one plain `SELECT` with bindings outside a transaction,
  /// without a lock, a variable or a comment, and with no call but of
  /// well-known functions, that was short the last time it ran and is prepared
  /// on that connection. A function behind a view is not seen.
  ///
  /// Not for a server behind a proxy: an answer of MySQL does not say what it
  /// answers, so nobody but the server may answer. ProxySQL, MaxScale and
  /// Aurora are found when the pool opens, and [connect] throws a
  /// [ConfigException]; there [fromConfig] shares none when it is only the
  /// default of the native engine ([DatabaseConfig.defaultSharedReads]).
  final int sharedReads;

  /// Where the pool counts its prepares, per connection [name] (`connection`
  /// label): `db_statement_prepares_total` (every prepare sent to the
  /// server, including those it refused with error 1461, which its
  /// `Com_stmt_prepare` leaves out), `db_statement_cache_misses_total`
  /// (queries whose statement was not kept and was prepared) and
  /// `db_statement_cache_evictions_total` (statements closed to make room).
  /// [MySqlDriver.fromConfig] uses the application's ([AppMetrics]); null
  /// counts nothing.
  final MetricsRegistry? metrics;

  /// Reads the server's `max_prepared_stmt_count` as `m`.
  static const String maxPreparedStatementsQuery =
      'SELECT @@max_prepared_stmt_count AS m';

  /// The warning for a pool of connection [name] whose [poolSize]
  /// connections, keeping [cacheSize] statements each, could hold more than
  /// a quarter of the server's [maxPreparedStatements]; null otherwise.
  static String? statementLimitWarning(
    String name, {
    required int poolSize,
    required int cacheSize,
    required int maxPreparedStatements,
  }) {
    final held = poolSize * cacheSize;
    if (held * 4 <= maxPreparedStatements) {
      return null;
    }
    return 'MySQL connection [$name]: this pool can keep $held prepared '
        'statements on the server ($poolSize connections (DB_POOL_SIZE) x '
        '$cacheSize (DB_STATEMENT_CACHE_SIZE)), more than a quarter of the '
        "server's max_prepared_stmt_count ($maxPreparedStatements). That "
        'limit is shared by every connection of every process and instance '
        'using the server; once it is reached the server refuses new '
        'prepares (error 1461). Lower DB_STATEMENT_CACHE_SIZE or '
        'DB_POOL_SIZE, or raise max_prepared_stmt_count on the server.';
  }

  /// Tells [onWarning] (standard error when null) the
  /// [statementLimitWarning] for the `max_prepared_stmt_count` that [ask]
  /// reads (a number or its text). Advice only, so it completes normally
  /// whatever happens: when [ask] throws, does not answer within [timeout]
  /// or answers something that is not a number, and when [onWarning]
  /// throws, nothing is said.
  static Future<void> warnOfStatementLimit(
    String name, {
    required int poolSize,
    required int cacheSize,
    required Future<Object?> Function() ask,
    void Function(String message)? onWarning,
    Duration timeout = probeGrace,
  }) async {
    try {
      final max = _wholeNumber(await ask().timeout(timeout));
      if (max == null) {
        return;
      }
      final message = statementLimitWarning(
        name,
        poolSize: poolSize,
        cacheSize: cacheSize,
        maxPreparedStatements: max,
      );
      if (message != null) {
        final void Function(String) warn = onWarning ?? stderr.writeln;
        warn(message);
      }
    } catch (_) {
      // Not answered, or nobody to tell: nothing to say.
    }
  }

  /// The server host.
  final String host;

  /// The server port (3306).
  final int port;

  /// The file of the server's Unix socket (`DB_SOCKET`), which the driver
  /// connects to in place of [host] and [port]; null for TCP.
  final String? unixSocket;

  /// Where the client connects to, a name or an address.
  Object get _address => switch (unixSocket) {
    final path? => InternetAddress(path, type: InternetAddressType.unix),
    null => host,
  };

  /// The database name.
  final String database;

  /// The user name.
  final String? username;

  /// The password.
  final String? password;

  /// The most connections the pool opens.
  final int maxConnections;

  /// Whether TLS is used.
  final bool secure;

  /// With [secure], whether the server certificate must chain to a trusted
  /// root ([securityContext], [sslCa], or the system roots) and name
  /// [host]. `false` keeps the traffic encrypted but accepts any
  /// certificate, which does not stop an active attacker. True by default,
  /// as in `mysql_dart` 4.
  final bool verifyServerCertificate;

  /// The trusted roots for [verifyServerCertificate]; the system roots
  /// (plus [sslCa]) when null.
  final SecurityContext? securityContext;

  /// A PEM file of the CA that signed the server certificate
  /// (`DB_SSLROOTCERT`, `MYSQL_ATTR_SSL_CA`), trusted beside the system
  /// roots when [securityContext] is null.
  final String? sslCa;

  /// The server's RSA public key, in PEM, that `caching_sha2_password`
  /// encrypts the password to over a connection without TLS
  /// (`DB_MYSQL_SERVER_PUBLIC_KEY`, as PDO's `MYSQL_ATTR_SERVER_PUBLIC_KEY`
  /// and the `mysql` client's `--server-public-key-path`). MySQL 8 asks
  /// for the password that way when the account's password is not in its
  /// cache yet: the first login after a restart, `FLUSH PRIVILEGES` or a
  /// password change. With it, the key is never asked of the server, where
  /// an active attacker could hand over their own and read the password.
  ///
  /// It covers `caching_sha2_password` only, MySQL 8's default: the client
  /// does not implement `sha256_password`, and refuses a switch to it or to
  /// `mysql_clear_password`. It does not stop a switch to
  /// `mysql_native_password`, which sends a hash of the password that can
  /// be attacked offline: TLS with `verify-full` is the full protection.
  /// Over TLS the password goes through the TLS connection and the key is
  /// not used.
  final String? serverPublicKey;

  /// Over a connection without TLS, whether the client may ask the server
  /// for its RSA public key when `caching_sha2_password` wants the full
  /// password ([serverPublicKey] says when), as the `mysql` client's
  /// `--get-server-public-key` (`DB_MYSQL_PUBLIC_KEY_RETRIEVAL`).
  ///
  /// `null`, the default: yes unless [serverPublicKey] is set, so such
  /// logins work as before. A key asked of the server is open to an active
  /// attacker, who can read the password: on a network you do not trust,
  /// use TLS or [serverPublicKey]. `false` refuses those logins instead
  /// (MySQL 8 then needs the password cached by a login over TLS or a
  /// socket first).
  final bool? allowPublicKeyRetrieval;

  /// Whether the pool may ask the server for its RSA public key: only
  /// without TLS, and as [allowPublicKeyRetrieval] says.
  bool get retrievesServerPublicKey =>
      !secure && (allowPublicKeyRetrieval ?? serverPublicKey == null);

  /// How `DB_SSLMODE` (any case, `-` or `_`) and a CA map to TLS, the same
  /// as the PostgreSQL driver and libpq, with MySQL's `--ssl-mode` names:
  ///
  /// - `disable`, `disabled`: no TLS.
  /// - `require`, `required`, `prefer`, `preferred`, `allow`: TLS without
  ///   checking the certificate (encrypted, but open to an active
  ///   attacker); with a [ca], checked, as libpq and the MySQL client do.
  /// - `verify-full`, `verify-identity`, `verify-ca`: TLS with the
  ///   certificate checked against the CA and the host name. `verify-ca` is
  ///   checked as strictly: `dart:io` reports a bad chain and a wrong host
  ///   name through the same callback, so the host cannot be left out.
  /// - empty: no TLS, or checked TLS when a [ca] is given, as PDO MySQL
  ///   (mysqlnd) verifies the server when `MYSQL_ATTR_SSL_CA` is set.
  /// - another value starting with `verify` (a misspelt `verify-full`):
  ///   checked, with a `warning` naming the value. A typo must not weaken
  ///   the check it asked for.
  /// - anything else: as `require`, with a `warning` naming the value.
  static ({bool secure, bool verify, String? warning}) sslOptions(
    Object? sslmode, {
    String? ca,
  }) {
    final mode = '${sslmode ?? ''}'.trim().toLowerCase().replaceAll('_', '-');
    final hasCa = ca != null && ca.isNotEmpty;
    return switch (mode) {
      '' => (secure: hasCa, verify: hasCa, warning: null),
      'disable' || 'disabled' => (secure: false, verify: false, warning: null),
      'require' ||
      'required' ||
      'prefer' ||
      'preferred' ||
      'allow' => (secure: true, verify: hasCa, warning: null),
      'verify-full' ||
      'verifyfull' ||
      'verify-identity' ||
      'verify-ca' => (secure: true, verify: true, warning: null),
      _ when mode.startsWith('verify') => (
        secure: true,
        verify: true,
        warning:
            'DB_SSLMODE "$sslmode" is not a known mode; using "verify-full" '
            '(TLS with the certificate and host name checked).',
      ),
      _ => (
        secure: true,
        verify: hasCa,
        warning:
            'DB_SSLMODE "$sslmode" is not a known mode; using "require" '
            '(TLS without certificate checks). Use disable, require or '
            'verify-full.',
      ),
    };
  }

  /// The connection collation (`utf8mb4_unicode_ci`).
  final String collation;

  /// The session time zone the application asks for (`DB_TIMEZONE`, or
  /// `timezone=` in `DB_URL`): an offset (`+07:00`), a zone the server
  /// knows by name (`Asia/Jakarta`), or `SYSTEM` for the zone of the server's host.
  /// [defaultSessionTimeZone] when null ([sessionTimeZone]).
  final String? timeZone;

  /// The session time zone without `DB_TIMEZONE`: UTC, the zone Daravel
  /// writes and reads dates in. Until 1.28.0 the session followed the
  /// server when `DB_TIMEZONE` was not set; `DB_TIMEZONE` set to the zone
  /// the session had then (`SELECT @@session.time_zone` on a connection
  /// that sets none) keeps that session.
  static const String defaultSessionTimeZone = '+00:00';

  /// The session time zone every connection of the pool sets: [timeZone],
  /// or [defaultSessionTimeZone] when that is not set.
  String get sessionTimeZone => timeZone ?? defaultSessionTimeZone;

  /// `DB_TIMEZONE` as a connection option: null when it is missing, empty
  /// or blank (`DB_TIMEZONE=` in `.env` is the default, not a zone named
  /// by an empty string, which the server refuses), otherwise the value
  /// without the blanks around it.
  static String? timeZoneOption(Object? value) => switch (value) {
    null => null,
    final Object text when '$text'.trim().isEmpty => null,
    final Object text => '$text'.trim(),
  };

  /// How long to wait for a connection.
  final Duration connectTimeout;

  /// How long a statement may run (`DB_QUERY_TIMEOUT`, 30 s like
  /// PostgreSQL; `null` for none). Without it a statement stuck on a lock
  /// wait, a stalled replica or a half-open connection held its pooled
  /// connection for ever, and once `maxConnections` were stuck every
  /// request on the isolate queued behind them. [statementTimeoutMode]
  /// says who enforces it.
  final Duration? queryTimeout;

  /// Where [queryTimeout] is enforced (#156). [StatementTimeoutMode.server],
  /// the default: each pooled connection sets `max_execution_time` (MySQL
  /// 5.7.8+, `SELECT` statements only) or `max_statement_time` (MariaDB
  /// 10.1+, every statement) once, and the server stops a statement past
  /// it with error 3024 or 1969, thrown as [StatementTimeoutException],
  /// without a second connection. A client backstop ([backstopGrace] later)
  /// closes a connection that still has not answered; in a transaction only
  /// where the server had to answer or stop the statement by then, and not a
  /// write or a `CALL`, for one. [StatementTimeoutMode.client] keeps
  /// the timeout of `mysql_dart` (`KILL QUERY` through a side connection);
  /// the driver falls back to it, with one [onWarning], when the server
  /// refuses `SET SESSION` (error 1227) or does not know the variable.
  final StatementTimeoutMode statementTimeoutMode;

  /// Told what the driver warns about: once when server-side timeouts fall
  /// back to the client, when the pool opens with a session that is not at
  /// UTC although `DB_TIMEZONE` is not set ([sessionOffsetWarning]), and when
  /// a query turned autocommit off; stderr when null.
  final void Function(String message)? onWarning;

  /// Added to [queryTimeout] for the client backstop of server mode.
  static const Duration backstopGrace = Duration(seconds: 5);

  /// SQL texts each connection remembers as checked to hold one statement
  /// (a statement without bindings is prepared once per connection and
  /// text, then runs as text).
  static const int singleStatementCacheSize = 256;

  /// The longest text (in UTF-16 code units) a connection remembers as
  /// checked; a longer one is checked every time it runs, so a
  /// connection holds at most [singleStatementCacheSize] times this
  /// (1 Mi UTF-16 code units, at most 2 MiB).
  static const int singleStatementMaxLength = 4096;

  /// Whether [sql] may change how the server splits text (`SET`, `CALL`,
  /// `EXECUTE`, MariaDB's `BEGIN NOT ATOMIC`, after blanks and comments),
  /// so a connection checks its texts again after it.
  static bool changesSplitting(String sql) =>
      _MySqlExecutor.changesSplitting(sql);

  /// Whether the pool's first connection read `max_prepared_stmt_count`
  /// ([warnOfStatementLimit]); reset when [connect] opens a new pool.
  bool _statementLimitChecked = false;

  /// False once the server refused the session timeout variable.
  bool _serverTimeouts = true;
  bool _warned = false;
  bool _warnedOfAutocommit = false;

  /// The server's `VERSION()`, read once by the first connection that
  /// needs it (strict sql_mode, the session timeout, MariaDB detection), and
  /// what that one was greeted with.
  ({String? greeting, String? version})? _versionOf;

  /// Whether statements are bounded by the server right now.
  bool get serverSideTimeouts =>
      statementTimeoutMode == StatementTimeoutMode.server &&
      _serverTimeouts &&
      (queryTimeout ?? Duration.zero) > Duration.zero;

  /// The statement setting [timeout] for the session on a server of
  /// [version] (MariaDB when it says so, or for a `mariadb` connection).
  static String sessionTimeoutStatement(
    Duration timeout, {
    required String? version,
    SqlDialect dialect = SqlDialect.mysql,
  }) {
    if (isMariaDb(version, dialect)) {
      final seconds = timeout.inMicroseconds / Duration.microsecondsPerSecond;
      return 'SET SESSION max_statement_time = $seconds';
    }
    return 'SET SESSION max_execution_time = ${timeout.inMilliseconds}';
  }

  /// The statement bounding a row-lock wait (`innodb_lock_wait_timeout`, in
  /// whole seconds, at least 1, the variable's minimum) for a
  /// `DB_QUERY_TIMEOUT` of [timeout]. `max_execution_time` bounds only
  /// `SELECT`, and the client backstop is off for a write inside a
  /// transaction, so without it an `UPDATE` waiting for a row lock there
  /// waited for the server's `innodb_lock_wait_timeout` (50 s by default)
  /// whatever `DB_QUERY_TIMEOUT` said. A wait that ends this way fails with
  /// error 1205, which `transaction(attempts:)` retries ([isRetryableError]).
  ///
  /// Without [serverTimeouts] (client mode, or a server that refused the
  /// statement timeout) it is [timeout] rounded up. With them it is kept
  /// at least half a second clear of the server's statement timeout, which
  /// also bounds a lock wait (every statement on MariaDB, `SELECT` with
  /// `FOR UPDATE` or a shared lock on MySQL), so the two never race (#761):
  ///
  /// - [timeout] of 1.5 s or more: half a second less, rounded down (30 s
  ///   gives 29, 2 s gives 1). Every lock wait, a write's or a locking
  ///   read's, ends first, with the retryable 1205, on both servers.
  /// - below 1.5 s, where the minimum forbids less: [timeout] rounded up,
  ///   plus one. The statement timeout ends the wait of a statement it
  ///   bounds ([StatementTimeoutException], 1969 or 3024, not retried); on
  ///   MySQL a write, which `max_execution_time` does not bound, waits
  ///   this longer time and fails with 1205.
  static String lockWaitStatement(
    Duration timeout, {
    bool serverTimeouts = false,
  }) {
    final ms = timeout.inMilliseconds;
    final int seconds;
    if (!serverTimeouts) {
      seconds = (ms / 1000).ceil();
    } else if (ms >= 1500) {
      seconds = (ms - 500) ~/ 1000;
    } else {
      seconds = (ms / 1000).ceil() + 1;
    }
    return 'SET SESSION innodb_lock_wait_timeout = ${seconds < 1 ? 1 : seconds}';
  }

  /// `ER_QUERY_TIMEOUT` of MySQL (3024) and `ER_STATEMENT_TIMEOUT` of
  /// MariaDB (1969): the server stopped a statement past its time.
  static bool isTimeoutCode(int code) => code == 3024 || code == 1969;

  /// Laravel's `'strict'` (`DB_STRICT`): `true` sets the strict
  /// `sql_mode` Laravel sets, `false` sets `NO_ENGINE_SUBSTITUTION` (no
  /// strict mode: a missing `NOT NULL` value becomes `''` or `0` as the
  /// server allows), `null` leaves the server's mode. A Laravel
  /// application's `config/database.php` usually has `'strict' => true`.
  final bool? strict;

  /// Laravel's `'modes'` (`DB_SQL_MODES`): an explicit `sql_mode`, over
  /// [strict].
  final List<String>? modes;

  /// Laravel's `'isolation_level'` (`DB_ISOLATION_LEVEL`), e.g.
  /// `READ COMMITTED`.
  final String? isolationLevel;

  /// MariaDB's `idle_transaction_timeout` (10.3+) for every connection of
  /// the pool (`DB_IDLE_TRANSACTION_TIMEOUT`, whole seconds, rounded up), on
  /// a `mariadb` connection or a server whose `VERSION()` says MariaDB:
  /// the server closes a connection that stays idle inside a transaction
  /// this long, rolling it back. MySQL has no such setting and ignores it
  /// (its `wait_timeout` closes idle connections outside transactions too).
  /// `null` keeps the server's setting.
  final Duration? idleTransactionTimeout;

  /// The session ids of the pool's open connections, for [sessionIds].
  final Map<my.MySQLConnection, String> _sessions =
      <my.MySQLConnection, String>{};

  /// Statements run on every new connection, after the session settings
  /// (time zone, lock wait, isolation level, `sql_mode`,
  /// [idleTransactionTimeout]) and before the server-side statement
  /// timeout of [queryTimeout] and [onConnectionOpen]
  /// (`init_commands`, `DB_INIT_COMMANDS`).
  final List<String> initCommands;

  /// Runs on every new connection of the pool, last.
  final FutureOr<void> Function(my.MySQLConnection connection)?
  onConnectionOpen;

  /// Reads how far the session's clock is from UTC, in seconds, as
  /// `session_offset`: `NOW()` follows the session `time_zone`,
  /// `UTC_TIMESTAMP()` does not, and both are taken at the start of the
  /// statement, so the difference is the session's offset.
  static const String sessionOffsetQuery =
      'SELECT TIMESTAMPDIFF(SECOND, UTC_TIMESTAMP(), NOW()) AS session_offset';

  /// The seconds in the answer of [sessionOffsetQuery] (an integer or its
  /// text, as the server's protocol gives it); null for anything else.
  static int? sessionOffsetOf(Object? value) => _wholeNumber(value);

  /// [value] as an `int`, from an integer or its text (as the server's
  /// protocol gives it); null for anything else.
  static int? _wholeNumber(Object? value) => switch (value) {
    final int seconds => seconds,
    final BigInt seconds when seconds.isValidInt => seconds.toInt(),
    final String text => int.tryParse(text.trim()),
    _ => null,
  };

  /// [seconds] east of UTC as `+07:00`, `-05:00` or `+05:30` (with `:ss`
  /// when it is not whole minutes).
  static String offsetText(int seconds) {
    final sign = seconds < 0 ? '-' : '+';
    final abs = seconds.abs();
    String two(int n) => n.toString().padLeft(2, '0');
    final text = '$sign${two(abs ~/ 3600)}:${two(abs % 3600 ~/ 60)}';
    return abs % 60 == 0 ? text : '$text:${two(abs % 60)}';
  }

  /// The warning for a session of connection [name] that is [offset]
  /// seconds east of UTC, or null when it is at UTC. [timeZone] is
  /// `DB_TIMEZONE` as configured, null when it is not set.
  ///
  /// Daravel writes and reads every date as UTC. MySQL and MariaDB convert
  /// a `TIMESTAMP` from the session zone to UTC when storing it and back
  /// when reading it (a `DATETIME` is kept as written). In a session east
  /// of UTC each `TIMESTAMP` Daravel writes is therefore stored that much
  /// before the real instant, west of UTC that much after it, and a
  /// `TIMESTAMP` a client in another session zone wrote reads back shifted.
  static String? sessionOffsetWarning(
    String name,
    int offset, {
    String? timeZone,
  }) {
    if (offset == 0) {
      return null;
    }
    final zone = offsetText(offset);
    final source = timeZone == null
        ? 'DB_TIMEZONE is not set and the driver asked for '
              '$defaultSessionTimeZone: an init command moved the session'
        : 'DB_TIMEZONE=$timeZone';
    final side = offset > 0 ? 'before' : 'after';
    final advice = timeZone == null
        ? 'Take the statement that sets time_zone out of the init '
              'commands, or, to keep the session as it is, set DB_TIMEZONE '
              'to that zone, which also ends this warning. A database that '
              'holds rows already: read "Session time zone" in the database '
              'guide first, because the TIMESTAMP values written so far '
              'keep their shift.'
        : 'Read "Session time zone" in the database guide before changing '
              'DB_TIMEZONE: the TIMESTAMP values written so far keep their '
              'shift.';
    return 'MySQL connection [$name]: the session time zone is UTC$zone, '
        'not UTC ($source). Daravel writes and reads dates as UTC, so a '
        'TIMESTAMP column stores each date it writes ${zone.substring(1)} '
        '(hh:mm) $side the real instant, and reads what a client in '
        'another session time zone wrote shifted by as much; DATETIME '
        'columns are kept as written. $advice';
  }

  /// The `sql_mode` Laravel 12's `MySqlConnector::getSqlMode` sets for
  /// [strict] and [modes] on a server of [version] (`null`: none).
  static String? sqlModeFor({
    bool? strict,
    List<String>? modes,
    String? version,
  }) {
    if (modes != null) {
      return modes.join(',');
    }
    if (strict == null) {
      return null;
    }
    if (!strict) {
      return 'NO_ENGINE_SUBSTITUTION';
    }
    const base =
        'ONLY_FULL_GROUP_BY,STRICT_TRANS_TABLES,NO_ZERO_IN_DATE,'
        'NO_ZERO_DATE,ERROR_FOR_DIVISION_BY_ZERO';
    // MySQL 8.0.11 removed NO_AUTO_CREATE_USER; PHP's version_compare sees
    // MariaDB 10+ as newer too.
    return _atLeast(version ?? '0', const [8, 0, 11])
        ? '$base,NO_ENGINE_SUBSTITUTION'
        : '$base,NO_AUTO_CREATE_USER,NO_ENGINE_SUBSTITUTION';
  }

  static bool _atLeast(String version, List<int> wanted) {
    final parts = [
      for (final part in RegExp(r'\d+').allMatches(version).take(3))
        int.parse(part.group(0)!),
    ];
    for (var i = 0; i < wanted.length; i++) {
      final have = i < parts.length ? parts[i] : 0;
      if (have != wanted[i]) {
        return have > wanted[i];
      }
    }
    return true;
  }

  /// The session settings for a new connection to a server of [version].
  List<String> sessionStatements(String? version) {
    final mode = sqlModeFor(strict: strict, modes: modes, version: version);
    return [
      if (isolationLevel != null)
        'SET SESSION TRANSACTION ISOLATION LEVEL $isolationLevel',
      if (mode != null) "SET SESSION sql_mode='$mode'",
      if (idleTransactionTimeout case final idle?
          when isMariaDb(version, dialect))
        'SET SESSION idle_transaction_timeout = '
            '${(idle.inMilliseconds / 1000).ceil()}',
      ...initCommands,
    ];
  }

  /// Whether a server of [version] is MariaDB: a `mariadb` connection, or a
  /// `mysql` one whose `VERSION()` says so.
  static bool isMariaDb(String? version, SqlDialect dialect) =>
      dialect == SqlDialect.mariadb ||
      (version ?? '').toLowerCase().contains('mariadb');

  Future<void> _configure(my.MySQLConnection connection) async {
    final timeout = queryTimeout;
    final serverTimeout = serverSideTimeouts && timeout != null;
    // One VERSION() read for every need: the strict sql_mode, the server
    // side statement timeout, and whether a `mysql` connection is MariaDB
    // (its idle_transaction_timeout). Again when another one answers: a pool
    // outlives the upgrade of its server, and MySQL 8 refuses the sql_mode of
    // 5.7. Two may open at once, to servers of two versions: each goes by its
    // own.
    final greeting = connection.serverVersion;
    var version = switch (_versionOf) {
      final known? when known.greeting == greeting => known.version,
      _ => null,
    };
    if (version == null &&
        ((strict == true && modes == null) ||
            serverTimeout ||
            (idleTransactionTimeout != null &&
                dialect != SqlDialect.mariadb))) {
      final result = await connection.execute('SELECT VERSION() AS v');
      version = result.rows.first.colByName('v') as String?;
      _versionOf = (greeting: greeting, version: version);
    }
    connection.isMariaDb = isMariaDb(version ?? greeting, dialect);
    if (timeout != null && timeout > Duration.zero) {
      // Before sessionStatements, so an initCommand of the application
      // that sets its own lock wait wins.
      await _setLockWait(connection, timeout, serverTimeouts: serverTimeout);
    }
    for (final statement in sessionStatements(version)) {
      await connection.execute(statement);
    }
    if (serverTimeout) {
      try {
        await connection.execute(
          sessionTimeoutStatement(timeout, version: version, dialect: dialect),
        );
        if (connection.isMariaDb) {
          connection.serverLimit = timeout;
        }
      } on MySQLServerException catch (error) {
        // 1227: no privilege; 1193: unknown variable (an older server).
        if (error.errorCode != 1227 && error.errorCode != 1193) {
          rethrow;
        }
        _serverTimeouts = false;
        // The lock wait was set for a statement timeout the server then
        // refused: back to the client rule, unless an initCommand set its
        // own for the session (sessionStatements ran after it).
        if (!initCommands.any(_setsSessionLockWait.hasMatch)) {
          await _setLockWait(connection, timeout, serverTimeouts: false);
        }
        if (!_warned) {
          _warned = true;
          final void Function(String) warn = onWarning ?? stderr.writeln;
          warn(
            'MySQL connection [$name]: the server refused the session '
            'statement timeout ($error); DB_QUERY_TIMEOUT is enforced by the '
            'client instead (KILL QUERY through a second connection).',
          );
        }
      }
    }
    await onConnectionOpen?.call(connection);
    if (!_statementLimitChecked) {
      // The pool's first connection: one read of the server's limit.
      _statementLimitChecked = true;
      await warnOfStatementLimit(
        name,
        poolSize: maxConnections,
        cacheSize: statementCacheSize,
        ask: () async =>
            (await connection.execute(maxPreparedStatementsQuery))
                .rows
                .firstOrNull
                ?.colByName('m'),
        onWarning: onWarning,
      );
    }
    await _identify(connection);
    if (_mayShare) {
      await _checkSharing(connection);
    }
  }

  /// Whether reads share connections now ([sharedReads]).
  bool get _mayShare => sharedReads > 1 && !_isSharingRefused;
  bool _isSharingRefused = false;

  /// Whether nobody asked for it: then a server where it cannot be is no
  /// fault of the configuration.
  bool _sharesByDefault = false;

  /// Whether what answers on [connection] is MySQL or MariaDB itself, which
  /// answers one after the other. When it is not, the first connection fails
  /// with a [ConfigException]; a later one, after a failover, ends the sharing
  /// with a warning. When it is only the default, it ends without a word.
  ///
  /// A connection that is lost during the check does not say what lost it.
  /// ProxySQL closes every one that is asked, so another is asked, and the
  /// second in a row that is lost is an answer.
  Future<void> _checkSharing(my.MySQLConnection connection) async {
    final wasLostBefore = _isCheckLost;
    var isAurora = false;
    try {
      final version = await connection.execute('SELECT @@aurora_version');
      isAurora = version.rows.isNotEmpty;
    } on MySQLServerException {
      // Unknown everywhere else.
    }
    final String fault;
    if (isAurora) {
      fault = 'the server is Aurora, where this was not tried';
    } else {
      final inOrder = await connection.answersInOrder(switch (_sharesByDefault
          ? const Duration(seconds: 1)
          : _orderLimit) {
        final limit when connectTimeout < limit * 2 => connectTimeout ~/ 2,
        final limit => limit,
      });
      _isCheckLost = inOrder == null;
      if (inOrder ?? false) {
        return;
      }
      if (inOrder == null && !wasLostBefore) {
        throw const OpenAnotherException();
      }
      fault =
          'three commands in one write did not get their answers in order, '
          'which happens behind ProxySQL and MaxScale';
    }
    final setting =
        'DB_MYSQL_SHARED_READS=$sharedReads cannot be used with MySQL '
        'connection [$name]: $fault.';
    if (_sharesByDefault) {
      _isSharingRefused = true;
    } else if (_pool == null) {
      throw ConfigException('$setting Remove the setting.');
    }
    if (_mayShare) {
      _isSharingRefused = true;
      final void Function(String) warn = onWarning ?? stderr.writeln;
      warn('$setting Each query has a connection to itself from now on.');
    }
    if (!connection.connected) {
      // The question ended it. Whoever needs it did not ask that.
      throw const OpenAnotherException();
    }
  }

  /// Whether the last connection that was asked by [_checkSharing] was lost.
  bool _isCheckLost = false;

  /// How long a server has for the answers of [_checkSharing], and never more
  /// than half of the time for the opening they are part of.
  static const Duration _orderLimit = Duration(seconds: 5);

  /// Lists [connection]'s session ([sessionIds]): its id, the server's
  /// identity, its tag and its user. A server that does not say
  /// them (a proxy, a fake) leaves the session unlisted, and so never
  /// ended; the connection is used all the same.
  Future<void> _identify(my.MySQLConnection connection) async {
    final row = (await connection.execute(
      'SELECT CONNECTION_ID() AS id, (SELECT USER '
      'FROM information_schema.PROCESSLIST WHERE ID = CONNECTION_ID()) '
      'AS user',
    )).rows.firstOrNull?.assoc();
    final id = int.tryParse('${row?['id']}');
    final user = row?['user'];
    if (id == null || user == null) {
      return;
    }
    final server = await _serverOf(connection);
    var tag = _noTag;
    if (connection.connectAttributes[sessionTagAttribute] case final sent?) {
      // Listed only when the server shows it back: performance_schema is on
      // (MySQL's default, not MariaDB's) and the account may read it.
      try {
        final shown = (await connection.execute(
          'SELECT ATTR_VALUE AS v FROM '
          'performance_schema.session_account_connect_attrs WHERE '
          "PROCESSLIST_ID = CONNECTION_ID() AND ATTR_NAME = '"
          "$sessionTagAttribute'",
        )).rows.firstOrNull?.assoc()['v'];
        if (shown == sent) {
          tag = sent;
        }
      } on MySQLServerException {
        // Not readable: the session is listed, and never ended.
      }
    }
    try {
      _origins[connection] = (
        id: id,
        server: server == _noTag ? await _hostOf(connection) : server,
        tag: tag,
      );
    } on MySQLServerException {
      // Not known: a statement of this connection is never killed.
    }
    _sessions[connection] = '$id:$server:$tag:$user';
    connection.onClose(() => _sessions.remove(connection));
  }

  /// The connection attribute that carries each connection's tag (12 hex
  /// digits), shown in `performance_schema.session_connect_attrs`: with
  /// it, [terminateSession] ends the session of that connection only.
  static const String sessionTagAttribute = 'daravel_tag';

  /// The tag part of a session id when the server does not show the tag.
  static const String _noTag = '-';

  static final Random _tags = Random.secure();

  /// A new connection's attributes: its tag ([sessionTagAttribute]).
  static Map<String, String> _connectAttributes() => {
    sessionTagAttribute: [
      for (var i = 0; i < 6; i++)
        _tags.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join(),
  };

  /// The id of each open connection's session, the server that gave it, and
  /// its tag ([_noTag] when the server does not show it).
  final Expando<({int id, String server, String tag})> _origins =
      Expando<({int id, String server, String tag})>('origins');

  /// Whether a `KILL QUERY` of [threadId] sent over [killer] stops the
  /// statement of [connection], and not one of another client: behind a
  /// load balancer or a proxy the second connection may reach another
  /// server, which gives the same numbers to its own sessions. On the same
  /// server the number is [connection]'s for as long as it is open. The tag
  /// also tells a server restarted while [connection] heard nothing of it.
  Future<bool> _mayKill(
    my.MySQLConnection connection,
    my.MySQLConnection killer,
    int threadId,
  ) async {
    final origin = _origins[connection];
    if (origin == null || origin.id != threadId) {
      return false;
    }
    final server = await _serverOf(killer);
    if (origin.server != (server == _noTag ? await _hostOf(killer) : server)) {
      return false;
    }
    if (origin.tag == _noTag) {
      return true;
    }
    final shown = (await killer.execute(
      'SELECT ATTR_VALUE AS v FROM '
      'performance_schema.session_account_connect_attrs WHERE '
      "PROCESSLIST_ID = $threadId AND ATTR_NAME = '$sessionTagAttribute'",
    )).rows.firstOrNull?.assoc()['v'];
    return shown == origin.tag;
  }

  /// The server's host name and port, for one that has no other identity
  /// ([_serverOf]).
  static Future<String> _hostOf(my.MySQLConnection connection) async =>
      '${(await connection.execute("SELECT CONCAT(@@hostname, ':', @@port) AS s")).rows.firstOrNull?.assoc()['s']}';

  /// Which statement reads the server's identity: `@@server_uuid` on
  /// MySQL, `@@server_uid` on MariaDB, none on a server with neither;
  /// found on the first connection.
  String? _serverQuery;
  bool _serverQueryFound = false;

  /// The server's identity ([_serverQuery]), or `-` for none: a session id
  /// is ended only on the server that gave it.
  Future<String> _serverOf(my.MySQLConnection connection) async {
    if (!_serverQueryFound) {
      for (final query in [
        'SELECT @@server_uuid AS s',
        'SELECT @@server_uid AS s',
      ]) {
        try {
          await connection.execute(query);
          _serverQuery = query;
          break;
        } on MySQLServerException {
          // Unknown system variable: the other one, or none.
        }
      }
      _serverQueryFound = true;
    }
    final query = _serverQuery;
    if (query == null) {
      return _noTag;
    }
    final value = (await connection.execute(query)).rows.firstOrNull
        ?.assoc()['s'];
    return value == null || '$value'.isEmpty ? _noTag : '$value';
  }

  /// A `SET` whose first assignment is the session's lock wait:
  /// `SET innodb_lock_wait_timeout = 7`, with `SESSION`, `LOCAL`, `@@`,
  /// `@@session.` or `@@local.` before the name, and `=` or `:=`. Not
  /// `SET GLOBAL` or `SET PERSIST`, nor a statement that only reads it.
  static final RegExp _setsSessionLockWait = RegExp(
    r'^\s*SET\s+(?:(?:SESSION|LOCAL)\s+|@@(?:SESSION\.|LOCAL\.)?)?'
    r'innodb_lock_wait_timeout\s*:?=',
    caseSensitive: false,
  );

  Future<void> _setLockWait(
    my.MySQLConnection connection,
    Duration timeout, {
    required bool serverTimeouts,
  }) async {
    try {
      await connection.execute(
        lockWaitStatement(timeout, serverTimeouts: serverTimeouts),
      );
    } on MySQLServerException catch (error) {
      // 1227: no privilege; 1193: unknown variable (no InnoDB).
      if (error.errorCode != 1227 && error.errorCode != 1193) {
        rethrow;
      }
    }
  }

  /// The sessions of the open connections:
  /// `<id>:<server>:<tag>:<user>`, the connection id, the server's
  /// `@@server_uuid` (MariaDB: `@@server_uid`), the connection's tag ([sessionTagAttribute], `-` when
  /// the server does not show it) and the user as the process list shows
  /// it (`service@tenant` for that user, whatever the host).
  @override
  List<String> sessionIds() => [
    for (final entry in _sessions.entries)
      if (entry.key.connected) entry.value,
  ];

  /// `KILL CONNECTION` of the session [id] ([sessionIds]), only while it is
  /// still that session, as its tag proves. The checks and the `KILL` run
  /// on one connection of the pool, held from the first check to the
  /// `KILL`, and the server's identity is read on it right before the
  /// `KILL`:
  ///
  /// - a connection of the same user holds the id;
  /// - that connection carries the id's tag
  ///   (`performance_schema.session_account_connect_attrs`);
  /// - the server is the one that gave the id.
  ///
  /// An id without a tag (the server does not show connection attributes
  /// to the account: performance_schema is off, MariaDB's default) is
  /// never killed: after a restart the same id, user and server may name
  /// another client's connection. [onWarning] says so.
  ///
  /// `false` for an id the server does not know, or that names another
  /// session. Each check and the `KILL` are bounded by [queryTimeout] (and
  /// [backstopGrace]) by closing this connection, never by a `KILL QUERY`
  /// from another one. A pooler in between (ProxySQL, MaxScale) can hand
  /// the connection to another client while it keeps its id: set
  /// `DB_TERMINATE_ORPHANED_SESSIONS=false` there.
  @override
  Future<bool> terminateSession(String id, {bool Function()? proceed}) async {
    final parts = id.split(':');
    if (parts.length < 4) {
      return false;
    }
    final connectionId = int.tryParse(parts[0]);
    final server = parts[1];
    final tag = parts[2];
    final user = parts.skip(3).join(':');
    if (connectionId == null) {
      return false;
    }
    if (tag == _noTag) {
      // Without the tag, nothing proves the id still names this session: a
      // server restarted since gives the id again, to the same user.
      final void Function(String) warn = onWarning ?? stderr.writeln;
      warn(
        '[$name] Session $connectionId of a killed worker is left: its '
        'ownership could not be proven (the server does not show the '
        "connection's tag: performance_schema is off, or the account may "
        'not read it).',
      );
      return false;
    }
    // A whole number, written in the statement: sent as text, with no
    // prepare between the last check and the KILL.
    final kill = 'KILL CONNECTION $connectionId';
    return _withConnection(
      (connection, _, _) async {
        if (proceed != null && !proceed()) {
          return false;
        }
        final holder = (await _bounded(
          connection,
          () => connection.execute(
            'SELECT USER AS user FROM information_schema.PROCESSLIST '
            'WHERE ID = $connectionId',
          ),
        )).rows.firstOrNull?.assoc()['user'];
        if (holder == null || holder != user) {
          return false;
        }
        final shown = (await _bounded(
          connection,
          () => connection.execute(
            'SELECT ATTR_VALUE AS v FROM '
            'performance_schema.session_account_connect_attrs WHERE '
            "PROCESSLIST_ID = $connectionId AND ATTR_NAME = '"
            "$sessionTagAttribute'",
          ),
        )).rows.firstOrNull?.assoc()['v'];
        if (shown != tag) {
          return false;
        }
        // The same server, read on this connection right before the KILL.
        if (await _bounded(connection, () => _serverOf(connection)) != server) {
          return false;
        }
        if (proceed != null && !proceed()) {
          return false;
        }
        try {
          // Asked once more as the KILL is written, with nothing awaited in
          // between: a close while it waited for its turn ends nothing.
          return await _bounded(
            connection,
            () =>
                connection.executeIf(kill, () => proceed == null || proceed()),
          );
        } on MySQLServerException catch (error) {
          if (error.errorCode == 1094) {
            return false;
          }
          rethrow;
        }
      },
      sql: kill,
      isQuery: false,
    );
  }

  /// How long a `ROLLBACK`, or the end of a session, is waited for.
  Duration get _endingLimit {
    final timeout = queryTimeout;
    return (timeout == null || timeout <= Duration.zero
            ? const Duration(seconds: 30)
            : timeout) +
        backstopGrace;
  }

  /// How long a server is waited for that says nothing at all to what it
  /// answers at once, or ends itself within [queryTimeout]; null without one.
  Duration? get _silenceLimit {
    final timeout = queryTimeout;
    return timeout == null || timeout <= Duration.zero
        ? null
        : timeout + backstopGrace;
  }

  /// [run] on [connection] for [terminateSession], bounded as a statement
  /// ([queryTimeout] and [backstopGrace], 30 s without a timeout): past
  /// it the connection is closed, and the pool replaces it. No `KILL QUERY`
  /// is sent from a second connection, as the client's own timeout would:
  /// nothing of an ending that outlived its supervisor reaches the server
  /// later.
  Future<T> _bounded<T>(
    my.MySQLConnection connection,
    Future<T> Function() run,
  ) {
    return run().timeout(
      _endingLimit,
      onTimeout: () {
        connection.getSocket().destroy();
        throw TimeoutException(
          'No answer while ending a session; the connection was closed.',
          _endingLimit,
        );
      },
    );
  }

  @override
  final String name;

  my.MySQLConnectionPool? _pool;

  /// The pool [connect] is opening, which [close] closes.
  my.MySQLConnectionPool? _opening;

  /// [SqlDialect.mariadb] for a `mariadb` connection, for what MariaDB adds.
  @override
  final SqlDialect dialect;

  @override
  bool get isConnected => _pool != null;

  /// MySQL errors worth retrying a whole transaction for: deadlock (1213),
  /// lock wait timeout (1205) and MariaDB's row changed since the
  /// transaction's snapshot (1020, `innodb_snapshot_isolation`).
  @override
  bool isRetryableError(Object error) =>
      error is MySQLServerException &&
      const {1213, 1205, 1020}.contains(error.errorCode);

  /// The errors of a server that is going or full: 1040 (too many
  /// connections), 1053 (shutdown in progress), 1203 (the server's
  /// `max_user_connections`), 1927 (MariaDB: connection was killed), 3169
  /// (MySQL: session was killed) and 4031 (MySQL: disconnected for
  /// inactivity).
  static const Set<int> unreachableCodes = {1040, 1053, 1203, 1927, 3169, 4031};

  /// Also a connection that is lost (the C client's 2006 and 2013, which this
  /// client words `Connection closed`), refused, or not logged in within the
  /// connect timeout.
  @override
  bool isUnreachable(Object error) => switch (error) {
    // Whatever ended the connection, nobody may be invited to try again.
    UnknownCommitException() => false,
    // Reads that shared a connection: they only read.
    BatchLostException() => true,
    // 1226 is any limit of the account; the others count per hour.
    MySQLServerException(:final errorCode, :final message) =>
      unreachableCodes.contains(errorCode) ||
          errorCode == 1226 && message.contains('max_user_connections'),
    // A statement that ran too long.
    MySQLTimeoutException() => false,
    MySQLClientException(:final message) =>
      message == 'Connection closed' || message.endsWith(': connection closed'),
    TransactionTimeoutException() => false,
    TimeoutException() => true,
    _ => UnreachableErrors.ofSocket(error, wasReached: _pool != null),
  };

  /// 1040, 1053 and 1203: the server refused the session, or it stops. Not the
  /// errors of a session that was killed or was idle, which say nothing about
  /// the statement.
  @override
  bool hasEnded(Object error) =>
      error is MySQLServerException &&
      const {1040, 1053, 1203, 1226}.contains(error.errorCode);

  @override
  bool mayStillRun(Object error) => switch (error) {
    StatementTimeoutException(:final isUnanswered) => isUnanswered,
    MySQLTimeoutException(:final isUnanswered) => isUnanswered,
    _ => false,
  };

  /// `ER_DUP_ENTRY` (1062), as Laravel matches "Integrity constraint
  /// violation: 1062".
  @override
  bool isUniqueConstraintError(Object error) =>
      error is MySQLServerException && error.errorCode == 1062;

  /// `ER_NO_SUCH_TABLE` (1146) that names [table] of [database]. The words
  /// around the name depend on the server's language, and the server may
  /// write names in lower case (`lower_case_table_names`).
  @override
  bool isMissingTableError(Object error, String table) =>
      error is MySQLServerException &&
      error.errorCode == 1146 &&
      !table.contains('.') &&
      error.message.toLowerCase().contains("'$database.$table'".toLowerCase());

  /// The server refusing a value as its column's or expression's type:
  /// out of range (1264, 1690), a truncated incorrect value (1292, a
  /// `CAST` of text that is not a number in strict mode), an incorrect
  /// value (1366) and data too long (1406).
  @override
  bool isDataException(Object error) =>
      error is MySQLServerException &&
      const {1264, 1292, 1366, 1406, 1690}.contains(error.errorCode);

  /// The server refusing the text of a bound value as the type of the
  /// column it is compared with: `ER_TRUNCATED_WRONG_VALUE` (1292,
  /// "Truncated incorrect %s value: '%s'"), `ER_WRONG_VALUE` (1525,
  /// "Incorrect %s value: '%s'": a text that is no date for a date column)
  /// and MySQL's `ER_CANNOT_CONVERT_STRING` (3854, "Cannot convert string
  /// '%s' from %s to %s": a text the column's character set does not
  /// hold) and `ER_IMPOSSIBLE_STRING_CONVERSION` (3988, "Conversion from
  /// collation %s into %s impossible for parameter": a text beyond latin1,
  /// such as an emoji, for a number column).
  ///
  /// The other codes of [isDataException] are not here: 1264, 1366 and 1406
  /// name a column and a row, so a row being written, and 1690 names an
  /// expression of the query whose value is out of range. A `CAST` of the
  /// query can raise 1292 on a row too; the code does not tell the two
  /// apart.
  @override
  bool isRefusedValue(Object error) =>
      error is MySQLServerException &&
      const {1292, 1525, 3854, 3988}.contains(error.errorCode);

  /// The server's error number of [error] as text (`1525`), or null when it
  /// is not an error of the server.
  @override
  String? errorCode(Object error) =>
      error is MySQLServerException ? '${error.errorCode}' : null;

  /// The roots the server certificate is checked against: [securityContext],
  /// or the system roots plus [sslCa]; null (the system roots) without
  /// either. A CA file that cannot be read throws a [StateError] naming the
  /// connection, the path and the settings it comes from.
  SecurityContext? tlsContext() {
    final ca = sslCa;
    if (securityContext != null || ca == null) {
      return securityContext;
    }
    try {
      return SecurityContext(withTrustedRoots: true)
        ..setTrustedCertificates(ca);
    } on Object catch (error) {
      throw StateError(
        'MySQL connection [$name]: cannot read the CA file "$ca" '
        '(DB_SSLROOTCERT or MYSQL_ATTR_SSL_CA): $error',
      );
    }
  }

  @override
  Future<void> connect() async {
    if (_pool != null) {
      return;
    }
    _statementLimitChecked = false;
    final pool = my.MySQLConnectionPool(
      host: _address,
      port: port,
      userName: username ?? 'root',
      password: password ?? '',
      maxConnections: maxConnections,
      databaseName: database,
      secure: secure,
      verifyServerCertificate: verifyServerCertificate,
      securityContext: secure ? tlsContext() : null,
      collation: collation,
      timeoutMs: connectTimeout.inMilliseconds,
      allowPublicKeyRetrieval: retrievesServerPublicKey,
      serverPublicKey: serverPublicKey,
      timeZone: sessionTimeZone,
      onConnectionOpen: _configure,
      connectAttributes: _connectAttributes,
      onFull: _serverIsFull,
      autoPreparedStatementCacheCapacity: statementCacheSize,
    );
    _opening = pool;
    try {
      // Fail fast on bad credentials or hosts instead of at the first query.
      // Bounded: mysql_dart 3 opened its socket without a timeout; 4 bounds
      // the TCP connect, TLS and authentication with timeoutMs, and this
      // stays as a second guard until the 4.x follow-up review.
      await pool.execute('SELECT 1').timeout(connectTimeout + probeGrace);
      if (!identical(_opening, pool)) {
        // close() came while the probe ran: the pool it closed is not to be
        // kept.
        throw MySQLClientException('Connection closed');
      }
    } catch (error, stack) {
      await pool.close();
      if (!my.MySQLConnectionPool.hasNoConnectionLeft(error)) {
        rethrow;
      }
      Error.throwWithStackTrace(
        PoolExhaustedException.refused(name, error, sql: 'SELECT 1'),
        stack,
      );
    } finally {
      if (identical(_opening, pool)) _opening = null;
    }
    _pool = pool;
    await _reportSessionOffset(pool);
  }

  /// When the pool last said that the server has no connection left.
  Stopwatch? _saidFull;

  /// The server refused the pool another connection, which goes on with the
  /// [connections] it has: said once a minute.
  void _serverIsFull(int connections, Object refusal) {
    if (_saidFull case final said? when said.elapsed.inSeconds < 60) {
      return;
    }
    _saidFull = Stopwatch()..start();
    final void Function(String) warn = onWarning ?? stderr.writeln;
    warn(
      fullServerWarning(
        name,
        refusal,
        connections: connections,
        wanted: maxConnections,
      ),
    );
  }

  /// `GET_LOCK` on a connection of its own. Its names are the server's, not
  /// one database's, so the database is part of the name. The lock belongs
  /// to the session: an implicit commit (every DDL statement has one) leaves
  /// it, the end of the connection releases it, and [AdvisoryLock.isHeld]
  /// asks for this session's id, so a proxy that answers from another
  /// connection does not pass for the holder.
  ///
  /// It is one server's: the nodes of a Galera cluster or a group that
  /// takes writes on several members do not see each other's.
  @override
  Future<AdvisoryLock?> advisoryLock(
    String name, {
    required Duration wait,
    void Function()? onWait,
  }) async {
    AdvisoryLock.checkedName(name);
    late final String lockName;
    final connection = await my.MySQLConnection.createConnection(
      host: _address,
      port: port,
      userName: username ?? 'root',
      password: password ?? '',
      databaseName: database,
      secure: secure,
      verifyServerCertificate: verifyServerCertificate,
      securityContext: secure ? tlsContext() : null,
      collation: collation,
      socketTimeout: connectTimeout,
      allowPublicKeyRetrieval: retrievesServerPublicKey,
      serverPublicKey: serverPublicKey,
    );
    Future<bool> isOne(String expression) async {
      final result = await connection.execute('SELECT $expression AS answer');
      return '${result.rows.first.colByName('answer')}' == '1';
    }

    // The end of the session releases the lock. close() refuses a connection
    // that waits for an answer (the keep-alive's), which would then stay
    // open, with the lock, for as long as this process lives.
    Future<void> end() async {
      try {
        await connection.close();
      } on Object {
        connection.getSocket().destroy();
      }
    }

    // What the server answers at once; past this it is gone, and the migration
    // would wait for it for ever. The connection is closed then.
    Future<T> inTime<T>(Future<T> Function() work) =>
        work().timeout(connectTimeout + probeGrace);

    try {
      await connection.connect(timeoutMs: connectTimeout.inMilliseconds);
      // As the pool's connections: a `USE` moves the migrations to another
      // database, and DATABASE() of the lock's name with them.
      for (final command in initCommands) {
        await inTime(() => connection.execute(command));
      }
      // Silent between two checks: longer than a short setting of the
      // server, and shorter than its default of 8 hours, for a host that
      // vanished.
      await inTime(
        () => connection.execute(
          'SET SESSION wait_timeout = ${AdvisoryLock.silenceLimit.inSeconds}',
        ),
      );
      final current = await inTime(
        () => connection.execute('SELECT DATABASE() AS name'),
      );
      lockName = _lockName(name, current.rows.first.colByName('name'));
      final taken = await AdvisoryLock.poll(
        () => inTime(() => isOne("GET_LOCK('$lockName', 0)")),
        wait: wait,
        onWait: onWait,
      );
      if (!taken) {
        await end();
        return null;
      }
    } catch (_) {
      await end();
      rethrow;
    }
    return AdvisoryLock(
      check: () => isOne("IS_USED_LOCK('$lockName') = CONNECTION_ID()"),
      join: (tx) async {
        final session = my.MySQLConnection.ofTransaction;
        if (session == null) {
          throw StateError('AdvisoryLock.join belongs into a transaction.');
        }
        // As [inTime]: without a limit for queries nothing else ends it.
        Future<Object?> ask(String sql) async {
          final limit = connectTimeout + probeGrace;
          final rows = await tx
              .select(sql)
              .timeout(
                limit,
                onTimeout: () {
                  session.getSocket().destroy();
                  throw TimeoutException('No answer to $sql', limit);
                },
              );
          return rows.single.values.single;
        }

        // Asked now: the migration may move its session to another database.
        final current = await ask('SELECT DATABASE() AS name');
        final work = _lockName('$name+', current);
        // The server counts how often a session takes one.
        if (_joined[session]?.contains(work) ?? false) {
          return true;
        }
        if ('${await ask("SELECT GET_LOCK('$work', 0) AS taken")}' != '1') {
          return false;
        }
        if (!(_joined[session] ??= {}).add(work)) {
          // Another join of this transaction was as fast, and it is given back
          // once.
          await ask("SELECT RELEASE_LOCK('$work') AS answer");
        }
        return true;
      },
      release: end,
    );
  }

  /// The name of the lock [name] of [database]: `daravel:migrate:` and 32
  /// digits of the SHA-1 of its name, for the server takes 64 characters. Not
  /// by the server's `SHA1()`, which MySQL 9.7 has only with a component.
  static String _lockName(String name, Object? database) {
    final hash = [
      for (final byte in sha1(utf8.encode('$database')).take(16))
        byte.toRadixString(16).padLeft(2, '0'),
    ].join();
    return 'daravel:$name:$hash';
  }

  /// The locks [AdvisoryLock.join] took on the session of each transaction that
  /// is under way: unlike a row lock they outlive the implicit commits of DDL,
  /// and the transaction's end too, so [transaction] gives them back.
  /// Of all drivers: the one of the transaction need not be the lock's.
  static final Map<my.MySQLConnection, Set<String>> _joined = {};

  /// Gives those of [_joined] back that are [connection]'s.
  Future<void> _leave(my.MySQLConnection connection) async {
    final locks = _joined.remove(connection) ?? const {};
    try {
      for (final lock in locks) {
        // The transaction has ended, and its caller waits for this.
        await connection.executeClosingAfter(
          "SELECT RELEASE_LOCK('$lock') AS answer",
          null,
          probeGrace,
          () => TimeoutException('No answer to RELEASE_LOCK', probeGrace),
        );
      }
    } on Object {
      // Broken or busy: its session ends, and the lock with it if it had it.
      connection.getSocket().destroy();
    }
  }

  /// Warns when the session of the pool just opened is not at UTC although
  /// `DB_TIMEZONE` is not set, once per pool ([warnOfSessionOffset]): the
  /// driver asked for [defaultSessionTimeZone], and an init command, which
  /// runs after it, moved the session. With `DB_TIMEZONE` set, the session
  /// time zone is the application's choice: nothing is asked and nothing
  /// is said.
  Future<void> _reportSessionOffset(my.MySQLConnectionPool pool) {
    if (timeZone != null) {
      return Future<void>.value();
    }
    return warnOfSessionOffset(
      name,
      () async => (await pool.withConnection(
        (connection) => connection.executeClosingAfter(
          sessionOffsetQuery,
          null,
          probeGrace,
          () => MySQLClientException('The session time was not told'),
        ),
      )).rows.firstOrNull?.colByName('session_offset'),
      onWarning: onWarning,
    );
  }

  /// Tells [onWarning] (standard error when null) the
  /// [sessionOffsetWarning] of connection [name] for the answer [ask]
  /// reads with [sessionOffsetQuery]; nothing at UTC, or for an answer that
  /// is not a number.
  ///
  /// Advice only, so it completes normally whatever happens: when [ask]
  /// throws or does not answer within [timeout], and when [onWarning]
  /// throws, nothing is said. What [ask] has not answered by then is left to
  /// finish or fail on its own.
  static Future<void> warnOfSessionOffset(
    String name,
    Future<Object?> Function() ask, {
    void Function(String message)? onWarning,
    Duration timeout = probeGrace,
  }) async {
    try {
      final offset = sessionOffsetOf(await ask().timeout(timeout));
      if (offset == null) {
        return;
      }
      final message = sessionOffsetWarning(name, offset);
      if (message != null) {
        final void Function(String) warn = onWarning ?? stderr.writeln;
        warn(message);
      }
    } catch (_) {
      // Not answered, or nobody to tell: nothing to say.
    }
  }

  /// Added to [connectTimeout] for the `SELECT 1` probe of [connect], and
  /// the whole time the session offset is waited for
  /// ([warnOfSessionOffset]).
  static const Duration probeGrace = Duration(seconds: 5);

  /// Statements running on the pool right now ([close] waits for them).
  int get inFlight => _inFlight;
  int _inFlight = 0;

  /// Of [inFlight], those that have their connection.
  int _lent = 0;

  /// What comes behind the query that is being asked ([_onReady] takes it).
  _QueryEnding<Object?>? _last;

  @override
  @internal
  // ignore: invalid_use_of_internal_member
  set ending(QueryEnding<Object?>? ending) => _last = ending;

  /// The pool's connections lent out and free, and the statements still
  /// waiting for one; null without [metrics] or while not connected
  /// (`db_pool_connections` and `db_pool_waiting`, #689).
  @override
  PoolUsage? poolUsage() {
    final pool = _pool;
    if (metrics == null || pool == null) {
      return null;
    }
    return PoolUsage(
      inUse: pool.activeConnectionsQty,
      idle: pool.idleConnectionsQty,
      waiting: _inFlight - _lent,
      readsSentAgain: sharedReads > 1 ? _sentAgain : null,
    );
  }

  @override
  void Function(Duration waited)? queryWaited;

  /// Tells [queryWaited] of a query that is done, and may be saved: what goes
  /// wrong there is no error of the query.
  void _tellWaited(Duration waited) {
    try {
      queryWaited?.call(waited);
    } catch (error) {
      final void Function(String) warn = onWarning ?? stderr.writeln;
      try {
        warn('A listener of the pool waits failed: ${diagnosisLine(error)}');
      } catch (_) {
        // Nobody is left to tell.
      }
    }
  }

  /// Where [_withConnection] observes each wait (`db_pool_wait_seconds`).
  late final LabelledHistogram? _poolWait = switch (metrics) {
    final registry? => AppMetrics.poolWait(registry, name),
    null => null,
  };

  /// How long [close] waits for in-flight statements before closing the
  /// pool under them: `mysql_dart`'s pool close never completes the
  /// callers still queued for a connection, so draining first keeps a
  /// graceful shutdown from hanging on them.
  Duration get drainTimeout => queryTimeout ?? const Duration(seconds: 30);

  @override
  Future<void> close() async {
    // Ends a connect() under way, even in a TLS handshake the server never
    // answers: it fails with the pool's `Connection closed`.
    final opening = _opening;
    _opening = null;
    await opening?.close();
    final pool = _pool;
    _pool = null;
    if (pool == null) {
      return;
    }
    final deadline = DateTime.now().add(drainTimeout);
    while (_inFlight > 0 && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await pool.closeForGood();
    _looks.stop();
    if (_waits.isEmpty) {
      _waitTimer?.cancel();
      _waitTimer = null;
    }
  }

  my.MySQLConnectionPool get _session {
    final pool = _pool;
    if (pool == null) {
      throw StateError(
        'MySQL connection [$name] is not open; call connect() first.',
      );
    }
    return pool;
  }

  /// Runs [body] on a pooled connection: at once when one is ready
  /// ([_onReady]), else on the next that is ([_onNext]).
  ///
  /// The list of [bindings] is the caller's, who may change it while the
  /// statement waits: [body] is given what they were at the call.
  Future<T> _withConnection<T>(
    Future<T> Function(
      my.MySQLConnection connection,
      List<Object?> bindings,
      _Ending<T>? ending,
    )
    body, {
    String sql = '',
    List<Object?> bindings = const [],
    bool ownTransaction = false,
    bool isQuery = true,
    _ReadText? read,
    bool asColumns = false,
  }) {
    final last = _last;
    _last = null;
    try {
      // Before a connection is taken: nothing is waited for between this and
      // the statement. One that has to wait for a connection asks again.
      TransactionLevel.throwIfGivenUp();
    } on Object catch (error, stack) {
      return Future<T>.error(error, stack);
    }
    if (_pool case final pool?
        when CancellationToken.current?.isCancelled != true) {
      if (pool.takeReady() case final lent?) {
        return _onReady(
          pool,
          lent,
          read == null
              ? (c, ending) => body(c, bindings, ending)
              : (c, _) =>
                    _timed(c, read.history, (c) => body(c, bindings, null)),
          sql,
          bindings,
          ownTransaction: ownTransaction,
          isQuery: isQuery,
          last: last,
        );
      }
    }
    final List<Object?> values;
    try {
      values = mysqlBindings(bindings) ?? const [];
    } on Object catch (error, stack) {
      return Future<T>.error(error, stack);
    }
    return _onNext(
      (connection) => body(connection, values, null),
      sql,
      bindings,
      ownTransaction: ownTransaction,
      isQuery: isQuery,
      read: read,
      asColumns: asColumns,
    );
  }

  /// [body] on [lent], which was free: with one future, for this is most
  /// queries of an application that has connections enough. An error takes a
  /// longer way ([_failedOn]).
  Future<T> _onReady<T>(
    my.MySQLConnectionPool pool,
    my.LentConnection lent,
    Future<T> Function(my.MySQLConnection connection, _Ending<T> ending) body,
    String sql,
    List<Object?> bindings, {
    required bool ownTransaction,
    required bool isQuery,
    _QueryEnding<Object?>? last,
  }) {
    _inFlight++;
    _lent++;
    final connection = lent.connection;
    Future<T> failed(Object error, StackTrace stack) => _failedOn(
      pool,
      lent,
      ownTransaction ? error : _neverSent(error, sql, bindings) ?? error,
      stack,
      ownTransaction,
    );
    final begun = my.ReadBatch.now;
    FutureOr<T> done(T value) {
      final bool leftOpen;
      if (!ownTransaction && _mayShare) {
        _ended(my.ReadBatch.now - begun - _roundTrip.time);
      }
      try {
        leftOpen = _used(connection, ownTransaction: ownTransaction);
      } catch (error, stack) {
        return _failedOn(pool, lent, error, stack, null);
      }
      if (pool.giveBack(lent) case final closing?) {
        return _closed(closing, value, leftOpen, isQuery && !ownTransaction);
      }
      _inFlight--;
      if (leftOpen) {
        throw _leftOpen;
      }
      if (isQuery && !ownTransaction) {
        _tellWaited(Duration.zero);
      }
      return value;
    }

    FutureOr<T> ended(T value) => !ownTransaction && _isUnsaved(connection)
        ? _save(connection).then((_) => done(value), onError: failed)
        : done(value);
    final behind = last is _QueryEnding<T> ? last : null;
    final ending = _Ending<T>(ended, failed, behind);
    final Future<T> running;
    try {
      ConnectionWaits.current?.begin(pool, maxConnections)(connected: true);
      PoolWaitProbe.current?.waited = Duration.zero;
      _poolWait?.observe(0);
      running = body(connection, ending);
    } catch (error, stack) {
      return failed(error, stack);
    }
    behind?.isTaken = true;
    // Else what the statement waits for does it ([_MySqlExecutor._send]).
    return ending.isTaken
        ? running
        : running.then(ending.value, onError: ending.error);
  }

  /// [value], once [closing] has closed the connection it came on.
  Future<T> _closed<T>(
    Future<void> closing,
    T value,
    bool leftOpen,
    bool tells,
  ) async {
    try {
      await closing;
      if (leftOpen) {
        throw _leftOpen;
      }
      if (tells) {
        _tellWaited(Duration.zero);
      }
      return value;
    } finally {
      _inFlight--;
    }
  }

  /// Gives [lent] back, and then fails with [error]. [ownTransaction] is null
  /// when the use of the connection has been ended ([_used]).
  Future<T> _failedOn<T>(
    my.MySQLConnectionPool pool,
    my.LentConnection lent,
    Object error,
    StackTrace stack,
    bool? ownTransaction,
  ) async {
    try {
      try {
        if (ownTransaction != null) {
          _used(lent.connection, ownTransaction: ownTransaction);
        }
      } finally {
        await pool.giveBack(lent, hadError: true);
      }
      Error.throwWithStackTrace(error, stack);
    } finally {
      _inFlight--;
    }
  }

  /// [body] on the next connection that is free.
  Future<T> _onNext<T>(
    Future<T> Function(my.MySQLConnection connection) body,
    String sql,
    List<Object?> bindings, {
    required bool ownTransaction,
    required bool isQuery,
    _ReadText? read,
    bool asColumns = false,
  }) async {
    final pool = _session;
    // Before a connection is asked for: this work was given up. One that has
    // to wait for the connection asks again after that.
    CancellationToken.current?.throwIfCancelled();
    // Whether [sql] may be with the server, and may write.
    var isLent = false;
    // The batch that others of have to run again on this connection.
    _SentReads? sent;
    _inFlight++;
    try {
      final shared = read != null && read.history.isShort
          ? _sharedRead(sql, bindings, read.history, asColumns: asColumns)
          : null;
      var waited = Duration.zero;
      var lent = await _whenFree(
        pool,
        sql,
        bindings,
        shared,
        (time) => waited = time,
      );
      if (shared != null && (lent == null || _goTogether(pool, lent, shared))) {
        if (await shared.answer.future case final result?) {
          final rows = _MySqlExecutor._rowsOf(
            _columns,
            sql,
            shared.read.rows!.known,
            result,
            binary: true,
          );
          _tellWaited(waited);
          return rows as T;
        }
        // Stopped for the others, and so undone. It keeps the connection it
        // had, unless that is closed.
        lent = await shared.next(queryTimeout);
        if (lent != null) {
          sent = shared.sent;
        } else {
          lent = await _whenFree(
            pool,
            sql,
            bindings,
            null,
            (time) => waited += time,
          );
        }
        try {
          CancellationToken.current?.throwIfCancelled();
          TransactionLevel.throwIfGivenUp();
          shared.checkTime(queryTimeout);
        } catch (_) {
          await _handOn(pool, lent!, sent);
          rethrow;
        }
      }
      isLent = true;
      final connection = lent!.connection;
      final T value;
      var leftOpen = false;
      try {
        _lent++;
        try {
          final begun = my.ReadBatch.now;
          value = read == null
              ? await body(connection)
              : await _timed(
                  connection,
                  read.history,
                  shared == null ? body : (c) => shared.within(this, c, body),
                );
          if (read == null && !ownTransaction) {
            _ended(my.ReadBatch.now - begun - _roundTrip.time);
          }
          if (!ownTransaction && _isUnsaved(connection)) {
            await _save(connection);
          }
        } finally {
          leftOpen = _used(connection, ownTransaction: ownTransaction);
        }
      } catch (_) {
        await _handOn(pool, lent, sent, hadError: true);
        rethrow;
      }
      if (_handOn(pool, lent, sent) case final closing?) {
        await closing;
      }
      if (leftOpen) {
        throw _leftOpen;
      }
      if (isQuery && !ownTransaction) {
        _tellWaited(waited);
      }
      return value;
    } on Exception catch (error, stack) {
      final unreachable = ownTransaction
          ? null
          : isLent
          ? _neverSent(error, sql, bindings)
          : _unreachable(error, sql, bindings);
      if (unreachable == null) {
        rethrow;
      }
      Error.throwWithStackTrace(unreachable, stack);
    } finally {
      _inFlight--;
    }
  }

  /// Gives [lent] to the next read of [sent] that has to run once more, and
  /// back to [pool] after the last one, or when it is not whole any more: then
  /// they look for another.
  Future<void>? _handOn(
    my.MySQLConnectionPool pool,
    my.LentConnection lent,
    _SentReads? sent, {
    bool hadError = false,
  }) {
    if (sent != null) {
      hadError = sent.hadError |= hadError;
      while (sent.again.isNotEmpty) {
        final next = sent.again.removeFirst();
        if (next.hasLeft) {
          continue;
        }
        if (lent.connection.isFree) {
          next.turn.complete(lent);
          return null;
        }
        next.turn.complete(null);
      }
    }
    return pool.giveBack(lent, hadError: hadError);
  }

  /// What the caller of [sql] is told when [error] says that the server is
  /// gone, and it is known that [sql] changed nothing: the server never got
  /// it, which only the driver can know, or it is a read that shared its
  /// connection. Null for every other error.
  DatabaseUnreachableException? _unreachable(
    Object error,
    String sql,
    List<Object?> bindings,
  ) => error is QueryException || !isUnreachable(error)
      ? null
      : DatabaseUnreachableException(name, error, sql: sql, bindings: bindings);

  /// The same for a statement that had its connection already.
  DatabaseUnreachableException? _neverSent(
    Object error,
    String sql,
    List<Object?> bindings,
  ) => error is Exception && _isBeforeSending(error)
      ? _unreachable(error, sql, bindings)
      : null;

  /// Whether the client says with [error] that it found its connection closed
  /// when it was to send the statement.
  static bool _isBeforeSending(Exception error) =>
      error is MySQLClientException &&
      error.message.startsWith('Can not ') &&
      error.message.endsWith(': connection closed');

  /// What is known of the statements that reads ran, by their text.
  late final StatementCache<_ReadText> _texts = StatementCache();

  /// [_ReadText] of a query with [bindings] that may go out with others, once
  /// it has been short; null when it may not.
  _ReadText? _readText(String sql, List<Object?> bindings) {
    // Without bindings it is no prepared statement.
    if (!_mayShare || bindings.isEmpty) {
      return null;
    }
    final text = _texts[sql] ??= _ReadText(isPlain: isPlainRead(sql));
    return text.isPlain ? text : null;
  }

  final PgRoundTrip _roundTrip = PgRoundTrip();

  /// Runs [body], one read alone on [connection], and tells [history] how long
  /// it took.
  Future<T> _timed<T>(
    my.MySQLConnection connection,
    _ReadHistory history,
    Future<T> Function(my.MySQLConnection connection) body,
  ) async {
    final begun = my.ReadBatch.now;
    final bytes = connection.bytesRead;
    final prepares = connection.prepareAttempts;
    try {
      final value = await body(connection);
      final now = my.ReadBatch.now;
      var time = _roundTrip.without(now - begun);
      if (connection.prepareAttempts != prepares) {
        time -= _roundTrip.time; // That went to the server and back too.
      }
      history.ran(
        time,
        connection.bytesRead - bytes,
        begun,
        now,
        isFirst: true,
      );
      _ended(time);
      _cancels.ended();
      return value;
    } on Exception catch (error) {
      if (error is StatementTimeoutException ||
          error is MySQLTimeoutException) {
        history.wasLong(my.ReadBatch.now);
      }
      rethrow;
    }
  }

  /// The reads that wait for a connection and may go out with others, and some
  /// that do not wait any more, in the order they came.
  final ListQueue<_SharedRead> _readers = ListQueue<_SharedRead>();

  /// How many reads a batch leaves behind, because their statements are not
  /// prepared on its connection, before it looks for no more.
  static const int _maxPassed = 16;

  /// A read that is about to wait; null when a value of it has code of its own
  /// (`toJson`), which must run once, and in its turn.
  _SharedRead? _sharedRead(
    String sql,
    List<Object?> bindings,
    _ReadHistory history, {
    required bool asColumns,
  }) {
    for (final value in bindings) {
      if (!(value == null ||
          value is String ||
          value is num ||
          value is bool ||
          value is DateTime ||
          value is Enum ||
          value is Uint8List)) {
        return null;
      }
    }
    return _SharedRead(
      my.BatchedRead(
        sql,
        mysqlBindings(bindings)!,
        numbers: true,
        rows: my.RowsWanted(
          known: _columns[sql],
          collect: asColumns ? MySqlRows.collect : null,
        ),
      ),
      history,
    );
  }

  /// Sends [first], which has waited longest and was given [lent], together
  /// with others that wait: those whose statement is prepared there, up to
  /// [sharedReads]. False when nobody comes along: then it runs alone.
  ///
  /// The connection is in use once for all of them: whoever waits for one
  /// alone, a transaction for one, gets it in its turn.
  bool _goTogether(
    my.MySQLConnectionPool pool,
    my.LentConnection lent,
    _SharedRead first,
  ) {
    final connection = lent.connection;
    _dropReaders();
    if (_readers.isEmpty ||
        !_mayShare ||
        !connection.isFree ||
        !connection.openedInAutocommit) {
      return false;
    }
    final batch = connection.readTogether();
    final executor = _executor(connection);
    try {
      if (!first.goInto(batch, executor)) {
        return false;
      }
    } catch (_) {
      return false; // Alone, it gives its error.
    }
    final reads = [first];
    final passed = <_SharedRead>[];
    while (_readers.isNotEmpty &&
        reads.length < sharedReads &&
        passed.length < _maxPassed) {
      final next = _readers.removeFirst();
      if (next.wait.isOver) {
        continue;
      }
      try {
        if (next.goInto(batch, executor)) {
          reads.add(next);
          next.joins(null, null);
        } else {
          passed.add(next);
        }
      } catch (error, stackTrace) {
        next.joins(error, stackTrace);
      }
    }
    passed.reversed.forEach(_readers.addFirst);
    if (reads.length == 1) {
      return false;
    }
    // One more than its callers, who are told at once when they are too late:
    // [close] waits until the connection is back.
    _inFlight++;
    _lent += reads.length + 1;
    var late = 0;
    for (final read in reads) {
      read.read.onLate = () {
        late++;
        _lent--;
        read.isLate = true;
        read.history.wasLong(my.ReadBatch.now);
        read.answer.completeError(read.tooLate(queryTimeout));
      };
    }
    final sent = _SentReads(batch, reads, executor.mayKill);
    void ended([Object? error, StackTrace? stackTrace]) {
      _sent.remove(sent);
      _lent -= reads.length - late;
      _used(connection, ownTransaction: false);
      final undone = error == null ? sent.undone() : const <_SharedRead>[];
      sent.again.addAll(undone);
      Future<void>? giveBack() {
        if (sent.mayStillCome) {
          batch.close();
        }
        return _handOn(pool, lent, sent, hadError: error != null);
      }

      // A KILL that is on its way must not hit the next one.
      final back = switch (sent.stopping) {
        null => giveBack(),
        final stopping => stopping.then((_) => giveBack()),
      };
      if (back == null) {
        _inFlight--;
      } else {
        back.whenComplete(() => _inFlight--).ignore();
      }
      for (final (i, read) in reads.indexed) {
        if (!read.isLate) {
          _finish(
            read,
            error,
            stackTrace,
            isFirst: i == 0,
            isUndone: undone.contains(read),
          );
        }
      }
    }

    for (final read in reads) {
      read.sent = sent;
    }
    batch.send(grace: backstopGrace).then((_) => ended(), onError: ended);
    _sent.add(sent);
    _looks.by(pgNow() + PgReadHistory.longPatience);
    return true;
  }

  /// The batches under way, and when they are looked at.
  final Set<_SentReads> _sent = {};
  late final PgAlarm _looks = PgAlarm(_lookAtSent);

  /// When a statement last ended, and how long the server had it. None of a
  /// batch does before all of it has.
  int _lastEnd = -PgReadHistory.restTime;
  int _lastTime = 0;

  void _ended(int time) {
    _lastTime = time;
    _lastEnd = my.ReadBatch.now;
  }

  /// Whether statements elsewhere really end, in less than half the time that a
  /// read has [ran] by [now]. If not, the server is slow and not this read, and
  /// to stop it would only give the server more to do. That a connection is
  /// free, or was used, says nothing of that.
  bool _endSooner(my.MySQLConnectionPool pool, int ran, int now) =>
      _lastTime < ran ~/ 2 &&
      now - _lastEnd < (pool.hasRoom ? PgReadHistory.restTime : ran ~/ 2);

  /// How many reads were stopped for others, and ran once more.
  int _sentAgain = 0;

  /// How many may be.
  final PgCancelBudget _cancels = PgCancelBudget();

  /// Sees to it that nobody waits long for one slow read of a batch while
  /// statements elsewhere end sooner: the server is asked to stop that read,
  /// which undoes it, and it runs once more after the others, alone.
  int _lookAtSent(int now) {
    final pool = _pool;
    var next = never;
    for (final sent in _sent.toList()) {
      final batch = sent.batch;
      final turn = batch.turn;
      if (pool == null || sent.stopping != null || turn >= batch.length) {
        continue; // The answer to its PING is on its way.
      }
      final history = sent.reads[turn].history;
      final time = my.ReadBatch.now;
      final ran = time - batch.turnBegan - _roundTrip.time;
      final left = history.patience - ran;
      if (left > 0) {
        next = min(next, now + left);
      } else if (sent.suspect != turn) {
        // Perhaps this process was held up, and its answer is there unread.
        sent.suspect = turn;
        next = min(next, now + 1000);
      } else if (sent.stopped != turn &&
          (_cancels.isSpent || !_endSooner(pool, ran, time))) {
        next = min(next, now + PgReadHistory.doubtfulTime);
      } else if (sent.stopped != turn) {
        history.wasLong(time);
        _cancels.spend();
        sent
          ..stopped = turn
          ..stopping = _stop(sent);
      } else {
        // Its last answer is still to come, and then the next one's turn.
        next = min(next, now + PgReadHistory.doubtfulTime);
      }
    }
    return next;
  }

  Future<void> _stop(_SentReads sent) async {
    try {
      final stop = sent.batch.stop(sent.mayKill);
      // If it may still come, nobody else gets this connection.
      if (!await stop.timeout(_orderLimit)) {
        sent.mayStillCome = true;
      }
    } on TimeoutException {
      sent.mayStillCome = true;
    } finally {
      sent.stopping = null;
      _looks.by(pgNow()); // The next one may take as long.
    }
  }

  /// Gives [shared] its answer, or [lost], the error of all its batch.
  void _finish(
    _SharedRead shared,
    Object? lost,
    StackTrace? stackTrace, {
    required bool isFirst,
    required bool isUndone,
  }) {
    if (lost != null) {
      shared.answer.completeError(lost, stackTrace);
      return;
    }
    if (isUndone) {
      _sentAgain++;
      if (shared.read case my.BatchedRead(mayBeCut: true, wasLong: false)) {
        // Its time went by with another in front of it.
        shared._since.reset();
      }
      shared.answer.complete(null);
      return;
    }
    final read = shared.read;
    final time = read.ended - read.begun - (isFirst ? _roundTrip.time : 0);
    if (read.error case final error?) {
      if (isTimeoutCode(error.errorCode)) {
        shared.history.wasLong(read.ended);
      }
      shared.answer.completeError(
        serverSideTimeouts && isTimeoutCode(error.errorCode)
            ? StatementTimeoutException(
                error.message,
                code: error.errorCode,
                timeout: queryTimeout,
              )
            : error,
        StackTrace.current,
      );
      return;
    }
    shared.history.ran(
      time,
      read.size,
      read.begun,
      read.ended,
      isFirst: isFirst,
    );
    _ended(time);
    _cancels.ended();
    shared.answer.complete(read.result);
  }

  /// Forgets those at the front that do not wait any more.
  void _dropReaders() {
    while (_readers.isNotEmpty && _readers.first.wait.isOver) {
      _readers.removeFirst();
    }
  }

  /// Ends a use of [connection]: whether it left a transaction open, for
  /// which the pool closes the connection.
  bool _used(my.MySQLConnection connection, {required bool ownTransaction}) {
    _lent--;
    if (metrics != null) {
      _countStatements(connection);
    }
    if (connection.openedInAutocommit) {
      if (connection.transactionOpen) {
        // Not after the COMMIT of DB.transaction: that work is done.
        return !ownTransaction;
      }
      if (!connection.autocommit) {
        _warnOfAutocommit();
      }
    }
    return false;
  }

  /// Ends what a call that succeeded outside `DB.transaction` left open on
  /// [connection], one opened with autocommit off: the next call that gets it
  /// is another request's, whose `ROLLBACK` would undo it, and whose reads
  /// would see the tables as they were. What a call left that failed goes with
  /// its connection, which the pool closes.
  Future<void> _save(my.MySQLConnection connection) async {
    try {
      await connection.executeClosingAfter(
        'COMMIT',
        null,
        _endingLimit,
        () => TimeoutException('No answer to COMMIT', _endingLimit),
      );
    } on MySQLServerException {
      rethrow;
    } catch (error, stackTrace) {
      Error.throwWithStackTrace(unknownCommit(error), stackTrace);
    }
  }

  static bool _isUnsaved(my.MySQLConnection connection) =>
      !connection.openedInAutocommit && connection.transactionOpen;

  /// The next connection of [pool] that is free, waiting at most
  /// [connectTimeout] for it: the pool queues callers without a bound, so one
  /// held by long transactions would make every request wait for ever. A
  /// caller that gives up gets a [PoolExhaustedException], or hears why the
  /// pool can open none; the connection the pool hands it later goes straight
  /// back.
  ///
  /// So does one whose [CancellationToken] is cancelled meanwhile, with its
  /// [OperationCancelledException].
  ///
  /// Null when [shared] was sent meanwhile, on the connection of another read
  /// ([_goTogether]).
  Future<my.LentConnection?> _whenFree(
    my.MySQLConnectionPool pool,
    String sql,
    List<Object?> bindings,
    _SharedRead? shared,
    void Function(Duration waited) told,
  ) {
    final token = CancellationToken.current;
    final probe = PoolWaitProbe.current;
    final ended = ConnectionWaits.current?.begin(pool, maxConnections);
    final result = Completer<my.LentConnection?>();
    Object explained(Object error) =>
        my.MySQLConnectionPool.hasNoConnectionLeft(error)
        ? PoolExhaustedException.refused(
            name,
            error,
            sql: sql,
            bindings: bindings,
          )
        : error;
    final wait = _PoolWait((waited) {
      ended?.call(connected: false);
      result.completeError(switch (pool.whyNone) {
        final error? => explained(error),
        null => PoolExhaustedException(
          name,
          waited,
          sql: sql,
          bindings: bindings,
        ),
      }, StackTrace.current);
    });
    _waits.add(wait);
    if (_waitTimer == null) {
      _watchWaits();
    }
    wait.cancelled = token?.onCancel(() {
      if (wait.isOver) {
        return;
      }
      _endWait(wait);
      ended?.call(connected: false);
      result.completeError(
        OperationCancelledException(token.reason),
        StackTrace.empty,
      );
    });
    void connected() {
      final waited = _endWait(wait);
      told(waited);
      ended?.call(connected: true);
      probe?.waited = waited;
      _poolWait?.observe(waited.inMicroseconds / 1e6);
    }

    if (shared != null) {
      shared
        ..wait = wait
        ..joins = (error, stackTrace) {
          if (wait.isOver) {
            return; // The look at its work cancelled that, and so this wait.
          }
          connected();
          if (error == null) {
            result.complete(null);
          } else {
            result.completeError(error, stackTrace);
          }
        };
      _dropReaders();
      _readers.add(shared);
    }
    pool
        .lend(
          isOver: () => wait.isOver,
          waits: (leave) => wait.isOver ? leave() : wait.leave = leave,
        )
        .then<void>(
          (lent) {
            if (wait.isOver) {
              pool.giveBack(lent);
              return;
            }
            connected();
            try {
              // Given up while it waited: the connection goes straight back. As
              // the caller's error, not the pool's, which would test it.
              token?.throwIfCancelled();
              TransactionLevel.throwIfGivenUp();
            } on Object catch (error, stack) {
              pool.giveBack(lent);
              result.completeError(error, stack);
              return;
            }
            result.complete(lent);
          },
          onError: (Object error, StackTrace stack) {
            if (wait.isOver) {
              return;
            }
            _endWait(wait);
            ended?.call(connected: false);
            result.completeError(explained(error), stack);
          },
        );
    return result.future;
  }

  /// The calls that wait for a connection, and some that did: they are
  /// dropped from the front. All wait equally long, so the first is the first
  /// to give up, and one timer does for all.
  final ListQueue<_PoolWait> _waits = ListQueue<_PoolWait>();
  Timer? _waitTimer;

  Duration _endWait(_PoolWait wait) {
    wait.end();
    while (_waits.isNotEmpty && _waits.first.isOver) {
      _waits.removeFirst();
    }
    return wait.watch.elapsed;
  }

  /// Gives up the waits whose time is up, and comes back for the next one.
  void _watchWaits() {
    _waitTimer = null;
    while (_waits.isNotEmpty) {
      final wait = _waits.first;
      if (!wait.isOver) {
        final left = connectTimeout - wait.watch.elapsed;
        if (left > Duration.zero) {
          // Not in the zone of the call: that may be a request's. A
          // millisecond more, as timers count in whole ones.
          _waitTimer = Zone.root.createTimer(
            left + const Duration(milliseconds: 1),
            _watchWaits,
          );
          return;
        }
        wait.end();
        wait.giveUp(wait.watch.elapsed);
      }
      _waits.removeFirst();
    }
  }

  /// The error of a call that left a transaction open: what it did not
  /// commit is rolled back.
  MySQLClientException get _leftOpen => MySQLClientException(
    'A statement on MySQL connection [$name] left a transaction open outside '
    'DB.transaction: its connection was closed, which rolls back what the '
    'call had not committed. Use DB.transaction, or end the transaction in '
    'the same call.',
  );

  /// Says once that a query left autocommit off. No error: what it wrote may
  /// be committed.
  void _warnOfAutocommit() {
    if (_warnedOfAutocommit) {
      return;
    }
    _warnedOfAutocommit = true;
    final void Function(String) warn = onWarning ?? stderr.writeln;
    warn(
      'MySQL connection [$name]: a query turned autocommit off. Its connection '
      'was closed, so the next query is in autocommit again. Use '
      'DB.transaction, or init_commands for every connection.',
    );
  }

  bool _warnedOfTimeZone = false;

  /// Says once that a query set the time zone of its session.
  void _warnOfTimeZone() {
    if (_warnedOfTimeZone) {
      return;
    }
    _warnedOfTimeZone = true;
    final void Function(String) warn = onWarning ?? stderr.writeln;
    warn(
      'MySQL connection [$name]: a query set the time_zone of its session. Its '
      'connection is closed after it, so the next query has the time zone of '
      'the configuration again. Set it with DB_TIMEZONE for every connection, '
      'or inside the DB.transaction that needs it.',
    );
  }

  /// What each connection's counts were when last added to [metrics].
  final Expando<_StatementCounts> _counted = Expando<_StatementCounts>();

  late final Map<String, String> _metricLabels = {'connection': name};

  late final Counter? _prepares = metrics?.counter(
    'db_statement_prepares_total',
    'Prepared statements sent to the server, including those it refused, '
        'by connection.',
  );

  late final Counter? _misses = metrics?.counter(
    'db_statement_cache_misses_total',
    'Queries whose prepared statement the connection did not keep '
        '(DB_STATEMENT_CACHE_SIZE) and prepared, by connection.',
  );

  late final Counter? _evictions = metrics?.counter(
    'db_statement_cache_evictions_total',
    'Prepared statements a connection closed to make room, by connection.',
  );

  /// Adds what [connection] prepared, missed and evicted since it was last
  /// counted to [metrics]: after each use, so a connection's setup
  /// statements count at its first query.
  void _countStatements(my.MySQLConnection connection) {
    final seen = _counted[connection] ??= _StatementCounts();
    if (connection.prepareAttempts == seen.attempts) {
      return;
    }
    seen.attempts = connection.prepareAttempts;
    final stats = connection.autoPreparedStatementCacheStats;
    if (stats.prepares != seen.prepares) {
      _prepares?.inc(_metricLabels, (stats.prepares - seen.prepares) * 1.0);
      seen.prepares = stats.prepares;
    }
    if (stats.misses != seen.misses) {
      _misses?.inc(_metricLabels, (stats.misses - seen.misses) * 1.0);
      seen.misses = stats.misses;
    }
    if (stats.evictions != seen.evictions) {
      _evictions?.inc(_metricLabels, (stats.evictions - seen.evictions) * 1.0);
      seen.evictions = stats.evictions;
    }
  }

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const [],
  ]) => _withConnection(
    (c, values, ending) => _executor(c, ending: ending).select(sql, values),
    sql: sql,
    bindings: bindings,
    read: _readText(sql, bindings),
  );

  /// [select] with the rows as `ColumnRows`, for the ORM.
  @override
  Future<List<Map<String, Object?>>> selectColumns(
    String sql,
    List<Object?> bindings,
  ) => _withConnection(
    (c, values, ending) =>
        _executor(c, ending: ending).selectColumns(sql, values),
    sql: sql,
    bindings: bindings,
    read: _readText(sql, bindings),
    asColumns: true,
  );

  @override
  Future<int> execute(String sql, [List<Object?> bindings = const []]) =>
      _withConnection(
        (c, values, ending) =>
            _executor(c, ending: ending).execute(sql, values),
        sql: sql,
        bindings: bindings,
      );

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const [],
  ]) => _withConnection(
    (c, values, ending) =>
        _executor(c, ending: ending).insertGetId(sql, values),
    sql: sql,
    bindings: bindings,
  );

  /// Runs [sql] as text, several statements included (`DB.unprepared`).
  ///
  /// When it fails, its connection is closed, not lent again: the script may
  /// have stopped inside a transaction of its own, before the `COMMIT`, or
  /// after a `SET`. The server rolls a transaction back that is open when the
  /// connection ends; a script it still runs then may go on to its `COMMIT`.
  @override
  Future<void> unprepared(String sql) => _withConnection((c, _, _) async {
    try {
      await _executor(c).unprepared(sql);
    } catch (_) {
      try {
        await c.close().timeout(connectTimeout);
      } catch (_) {
        c.getSocket().destroy(); // Busy, or not answering.
      }
      rethrow;
    }
  }, sql: sql);

  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) =>
      _withConnection((connection, _, _) async {
        try {
          return await connection.transactional<T>(
            (tx) async {
              final executor = _executor(tx, inTransaction: true);
              try {
                return await body(executor);
              } finally {
                executor._isOver = true;
              }
            },
            rollbackLimit: _endingLimit,
            limit: _silenceLimit,
          );
        } finally {
          if (_joined.isNotEmpty) {
            await _leave(connection);
          }
        }
      }, ownTransaction: true);

  /// The time of a read that has used some of it already, while its executor
  /// is made ([_SharedRead.within]).
  Duration? _timeLeft;

  /// The columns of the statements run last.
  final StatementCache<my.ResultColumns> _columns = StatementCache();

  _MySqlExecutor _executor(
    my.MySQLConnection connection, {
    bool inTransaction = false,
    _Ending<Object?>? ending,
  }) => _MySqlExecutor(
    connection,
    _timeLeft ?? queryTimeout,
    dialect,
    _columns,
    mayKill: (killer, threadId) => _mayKill(connection, killer, threadId),
    onZoneSet: _warnOfTimeZone,
    serverSide: serverSideTimeouts,
    inTransaction: inTransaction,
    ending: ending,
  );
}

/// How long one statement of [_executor] may take: what its work has left, or
/// the query timeout.
final class _StatementLimit {
  _StatementLimit(this._executor, {this.mayTakeLong = false});

  final _MySqlExecutor _executor;

  /// Whether the query timeout is not for the statement
  /// ([_MySqlExecutor._mayTakeLong]): only its work limits it.
  final bool mayTakeLong;
  final CancellationToken? _work = CancellationToken.current;
  Duration _given = Duration.zero;

  /// Whether the work's limit, not the query timeout, bounds the statement.
  bool ofWork = false;

  /// The limit when the statement's turn comes. Throws when the work was
  /// given up.
  Duration? atTurn() {
    final left = _executor._limit(mayTakeLong: mayTakeLong);
    ofWork = left != null;
    _given = left ?? Duration.zero;
    return left ?? _most;
  }

  /// The longest that it may take without such work; null without a limit. In
  /// a transaction the server has its time first, as at any `SELECT` there.
  Duration? get _most {
    final timeout = _executor._queryTimeout;
    return timeout == null || mayTakeLong
        ? null
        : _executor.serverSide && _executor.inTransaction
        ? timeout + MySqlDriver.backstopGrace
        : timeout;
  }

  /// How much longer it may take once that has passed. What a request leaves
  /// behind when it has answered in time is not bound by the request's limit
  /// any more.
  Duration more() {
    final work = _work;
    if (!ofWork || work == null || work.isCancelled) {
      return Duration.zero;
    }
    final left = work.remaining;
    if (left != null) {
      _given += left;
      return left;
    }
    ofWork = false;
    final most = _most;
    // No limit of the client's.
    return most == null ? const Duration(days: 3650) : most - _given;
  }
}

/// A call that waits for a connection of the pool.
final class _PoolWait {
  _PoolWait(this.giveUp);

  /// Ends the wait of a call that has waited too long.
  final void Function(Duration waited) giveUp;
  final Stopwatch watch = Stopwatch()..start();

  /// Whether it has a connection, an error, or has given up.
  bool isOver = false;

  /// Ends it when its work is cancelled.
  CancellationListener? cancelled;

  /// Takes it out of the queue of the pool, once it stands in it: a long
  /// transaction may have the last connection, and the queue would keep each
  /// that has given up, with all of its request.
  void Function()? leave;

  void end() {
    isOver = true;
    leave?.call();
    cancelled?.remove();
  }
}

/// The text of a read, for `DB_MYSQL_SHARED_READS`.
final class _ReadText {
  _ReadText({required this.isPlain});

  final bool isPlain;
  final _ReadHistory history = _ReadHistory();
}

/// What the runs of a read have shown. Here all of a batch wait for its
/// slowest read, not only those behind it, so the limit is lower than that of
/// [PgReadHistory].
final class _ReadHistory {
  /// Longer than this on the server, in microseconds, and it runs alone. It
  /// counts for the shortest of the last runs, as a busy moment makes a run
  /// longer.
  static const int maxShortest = 500;

  final PgReadHistory _runs = PgReadHistory();
  int? _shortest;

  bool get isShort => _runs.isShort && _shortest! <= maxShortest;

  /// How long others wait for it ([PgReadHistory.patience]).
  int get patience => _runs.patience;

  /// As [PgReadHistory.ran]; [isFirst] when no other read was sent before it
  /// in the same write. The time of the others can be too short: answers that
  /// came while this process was busy are read at once.
  void ran(int time, int size, int begun, int now, {required bool isFirst}) {
    if (isFirst) {
      final shortest = _shortest;
      // It grows each time: the table may have grown, and the first runs can
      // count as less than 0, as the way to the server is not known yet.
      _shortest = max(
        0,
        shortest == null ? time : min(time, shortest + (shortest >> 2) + 16),
      );
    }
    _runs.ran(time, size, begun, now);
  }

  void wasLong(int now) => _runs.wasLong(now);
}

/// Reads that went out together, and whether one of them takes long.
final class _SentReads {
  _SentReads(this.batch, this.reads, this.mayKill);

  final my.ReadBatch batch;
  final List<_SharedRead> reads;
  final my.MayKill mayKill;

  /// The place of the one that took long at the last look, and of the last one
  /// that the server was asked to stop, once at most.
  int suspect = -1;
  int stopped = -1;

  /// While it is asked.
  Future<void>? stopping;

  /// Whether nobody knows if a KILL was done.
  bool mayStillCome = false;

  /// Those that were stopped and have the connection once more, one after the
  /// other, and whether one of them has failed on it.
  final ListQueue<_SharedRead> again = ListQueue<_SharedRead>();
  bool hadError = false;

  /// Those that must run once more, now that all have their answers, the one
  /// that took long last. The server gives what it stopped an error; but
  /// MariaDB (measured on 11.8) now and then ends a `SELECT` that is stopped
  /// while it is planned with the answer to nothing: no rows, or a count of 0.
  /// So unless there is an error for each KILL, no answer of a MariaDB that
  /// came after the first of them is believed, nor one that the server's own
  /// limit may have ended so.
  List<_SharedRead> undone() {
    final from = batch.killedFrom ?? reads.length;
    final errors = reads.skip(from).where((read) => read.saysStopped).length;
    final areTold = batch.tellsWhatItStops || errors >= batch.kills;
    final all = [
      for (final (i, read) in reads.indexed)
        if (!read.isLate &&
            (read.read.mayBeCut ||
                i >= from && (read.hasError ? !read.isTimeout : !areTold)))
          read,
    ];
    final slow = stopped < from ? null : reads[stopped];
    return slow != null && all.remove(slow) ? [...all, slow] : all;
  }
}

/// A read that waits for a connection, or for others to take it along.
final class _SharedRead {
  _SharedRead(this.read, this.history) {
    answer.future.ignore();
  }

  final my.BatchedRead read;
  final _ReadHistory history;
  final Zone _zone = Zone.current;
  late _StatementLimit _limit;

  late final _PoolWait wait;

  /// Ends the wait: it goes along with another, or fails.
  late final void Function(Object? error, StackTrace? stackTrace) joins;

  /// Null when it was stopped for the others of its batch, and undone.
  final Completer<my.IResultSet?> answer = Completer<my.IResultSet?>();
  final Stopwatch _since = Stopwatch();

  /// The batch it went with, and after a KILL that connection, once it is its
  /// turn; null when it has to look for another.
  late final _SentReads sent;
  final Completer<my.LentConnection?> turn = Completer<my.LentConnection?>();

  /// Whether the server answered with an error. After a KILL for its batch that
  /// can be what the KILL did, unless its time was up ([isTimeout]). An error
  /// of its own comes again.
  bool get hasError => read.error != null;
  bool get isTimeout => MySqlDriver.isTimeoutCode(read.error?.errorCode ?? 0);

  /// Whether that is an error of a statement that was stopped: 1317, but while
  /// it sorts 1028 on MySQL 5.7 and 8.0, and at times 1034 on MariaDB.
  bool get saysStopped =>
      const {1317, 1028, 1034}.contains(read.error?.errorCode);

  /// Whether its caller has been told that it took too long.
  bool isLate = false;

  /// Adds it to [batch], with the time it may take from now; false when its
  /// statement is not prepared there. Throws when its work was given up, or a
  /// value cannot be sent.
  bool goInto(my.ReadBatch batch, _MySqlExecutor executor) {
    _zone.run(() {
      // It is sent from the zone of another read, and has waited.
      TransactionLevel.throwIfGivenUp();
      _limit = _StatementLimit(executor);
      final time = _limit.atTurn();
      read
        ..limit = time == null || _limit.ofWork || !executor.serverSide
            ? time
            // The server ends it, also when others were in front of it.
            : time + MySqlDriver.backstopGrace
        ..more = _limit.more;
    });
    final goes = batch.add(read);
    if (goes) {
      _since.start();
    }
    return goes;
  }

  /// The connection of its [turn]. It waits no longer than [timeout] and the
  /// work it is of leave it: in front of it are a KILL that may never be
  /// answered, and others that run once more.
  Future<my.LentConnection?> next(Duration? timeout) {
    final work = CancellationToken.current;
    final own = timeout == null ? null : timeout - _since.elapsed;
    final ofWork = work?.remaining;
    if (ofWork == null || own != null && own <= ofWork) {
      return own == null
          ? turn.future
          : turn.future.timeout(
              own,
              onTimeout: () {
                hasLeft = true;
                throw tooLate(timeout);
              },
            );
    }
    return turn.future.timeout(
      ofWork,
      onTimeout: () {
        if (work!.remaining != Duration.zero) {
          return next(timeout); // That has ended in time.
        }
        hasLeft = true;
        throw MySQLTimeoutException(
          'Query timed out after $ofWork, while it waited to run once more',
        );
      },
    );
  }

  /// Whether it waits for its [turn] no more: the next one has it.
  bool hasLeft = false;

  /// Throws when nothing is left of [timeout] since it was sent.
  void checkTime(Duration? timeout) {
    if (timeout != null && _since.elapsed >= timeout) {
      throw tooLate(timeout);
    }
  }

  /// [body] on [connection], in what is left of its time.
  Future<T> within<T>(
    MySqlDriver driver,
    my.MySQLConnection connection,
    Future<T> Function(my.MySQLConnection connection) body,
  ) {
    final timeout = driver.queryTimeout;
    if (timeout != null && _since.isRunning) {
      driver._timeLeft = timeout - _since.elapsed;
    }
    try {
      return body(connection);
    } finally {
      driver._timeLeft = null;
    }
  }

  /// The error of its caller when its time is up.
  Object tooLate(Duration? timeout) => _limit.ofWork
      ? MySQLTimeoutException('Query timed out after ${read.limit}')
      : StatementTimeoutException(
          'No answer ${read.limit} after the statement was sent, together '
          'with those of other callers (DB_MYSQL_SHARED_READS).',
          timeout: timeout,
        );
}

/// A connection's statement counts already added to [MySqlDriver.metrics].
final class _StatementCounts {
  int attempts = 0;
  int prepares = 0;
  int misses = 0;
  int evictions = 0;
}

// ignore: invalid_use_of_internal_member
typedef _QueryEnding<T> = QueryEnding<T>;

/// What is done behind the answer to a statement on a connection lent for it
/// alone: the connection is given back, and then the caller is told.
final class _Ending<T> {
  _Ending(this._value, this._error, this._last);

  final FutureOr<T> Function(T value) _value;
  final Future<T> Function(Object error, StackTrace stack) _error;

  /// What the caller of the driver has behind that.
  final _QueryEnding<T>? _last;

  FutureOr<T> value(T value) {
    final last = _last;
    if (last == null) {
      return _value(value);
    }
    final FutureOr<T> ended;
    try {
      ended = _value(value);
    } catch (error, stack) {
      last.error(error, stack);
    }
    return ended is Future<T> ? _behind(ended, last) : last.value(ended);
  }

  Future<T> error(Object error, StackTrace stack) => switch (_last) {
    null => _error(error, stack),
    final last => _behind(_error(error, stack), last),
  };

  /// [answer], and [last] behind it.
  static Future<T> _behind<T>(Future<T> answer, _QueryEnding<T> last) {
    // Leads the trace that [last] takes of an error of the server on to who
    // awaits the query: the future they have goes on in this one.
    @pragma('vm:awaiter-link')
    late final Future<T> told;
    return told = answer.then(
      last.value,
      onError: (Object error, StackTrace stack) =>
          _fail(last, error, stack, told),
    );
  }

  /// [told]: the closure that calls this has to hold it, for the trace.
  static Never _fail<T>(
    _QueryEnding<T> last,
    Object error,
    StackTrace stack,
    Future<T> told,
  ) => last.error(error, stack);

  /// Whether whoever waits for the answer does it, in the same callback: then
  /// no future of its own is needed.
  bool isTaken = false;
}

/// Runs statements on one connection (a pooled one, or a transaction's).
final class _MySqlExecutor
    implements
        ColumnSelect,
        UnpreparedExecutor,
        OpenTransaction,
        SeenEnds,
        SavepointExecutor {
  _MySqlExecutor(
    this._connection,
    this._queryTimeout,
    this.dialect,
    this._columns, {
    required this.mayKill,
    required this.onZoneSet,
    this.serverSide = false,
    this.inTransaction = false,
    this._ending,
  }) : _told = _connection.transactionOpen;

  final my.MySQLConnection _connection;

  /// The columns each statement gave the last time.
  final StatementCache<my.ResultColumns> _columns;

  /// Whether another connection reaches this one's session.
  final my.MayKill mayKill;

  /// Told of a single statement outside a transaction that sets the time zone
  /// of the session, which ends with the call.
  final void Function() onZoneSet;
  final Duration? _queryTimeout;

  /// The server bounds statements (`max_execution_time`).
  final bool serverSide;

  /// Inside a transaction: the client backstop is not for what may take long
  /// ([_mayTakeLong]).
  final bool inTransaction;

  /// What is to be done behind the answer, for the one statement of a
  /// connection lent for it.
  final _Ending<Object?>? _ending;

  /// Whether the body of the transaction has returned: a statement that comes
  /// now would run after its COMMIT, on its own.
  bool _isOver = false;

  void _ensureOpen() {
    if (_isOver) {
      throw _tooLate;
    }
  }

  static const _tooLate = MySQLClientException(
    'The transaction has ended, and this statement of it came too late. '
    'Await every statement in the body of a transaction.',
  );

  @override
  final SqlDialect dialect;

  /// SQL texts of this connection a `prepare` accepted as one statement,
  /// most recently used last. Kept per connection, since `sql_mode`
  /// (`ANSI_QUOTES`, `NO_BACKSLASH_ESCAPES`) and the connection's character
  /// set change how a text splits; the [Expando] drops an entry with the
  /// connection the pool replaced.
  static final Expando<_SingleStatements> _single = Expando<_SingleStatements>(
    'single statements',
  );

  /// Whether [sql] may change how the server splits text, by its first
  /// keyword after blanks and comments:
  ///
  /// - `SET` (`sql_mode`, `NAMES`, `character_set_client`; MariaDB's
  ///   `SET STATEMENT … FOR` too), also inside a leading executable comment
  ///   (`/*!40101 SET NAMES utf8mb4 */` as mysqldump writes it, MariaDB's
  ///   `/*M!100616 SET … */` as mariadb-dump writes it);
  /// - `CALL`: MySQL's manual says a routine runs with the `sql_mode` it was
  ///   created with, but not that the caller's mode is restored when it
  ///   returns;
  /// - `EXECUTE` (a statement prepared with `PREPARE … FROM`, MariaDB's
  ///   `EXECUTE IMMEDIATE`) and MariaDB's `BEGIN NOT ATOMIC` block, which
  ///   may run a `SET` of their own;
  /// - MariaDB's compound statements outside a routine: `IF`, `CASE`,
  ///   `WHILE`, `LOOP`, `REPEAT`, `FOR`. Measured on MariaDB 11.8, they
  ///   prepare (no 1295) and run as text; `sql_mode` comes back as it was
  ///   once the block ends, but `SET NAMES` inside one stays. MySQL 8.4
  ///   refuses them (1064);
  /// - a statement starting with a label (`l: BEGIN NOT ATOMIC …`), which
  ///   MariaDB 11.8 refuses outside a routine (1064) but which costs
  ///   nothing to notice;
  /// - any text with an executable comment (`/*!…`, `/*M!…`) before its
  ///   first keyword or between the keywords read here, whatever the
  ///   comment holds: MySQL skips every `/*M!…*/` and both servers skip a
  ///   version above their own, so the keyword inside one may not be what
  ///   runs (`/*M!100000 SELECT 1 */ SET …` on MySQL).
  ///
  /// A known limit: a trigger or stored function that sets `sql_mode`,
  /// fired by an ordinary statement, is not noticed. The manual says they
  /// run with the mode they were created with, not whether the caller's
  /// is restored.
  ///
  /// One pass over the text, without a regular expression: a pattern
  /// skipping repeated comments backtracked exponentially (26 empty
  /// comments took 14 s).
  static bool changesSplitting(String sql) {
    final start = _skipIgnored(sql, 0);
    // A conditional comment before the first keyword, or between the
    // keywords read below, may be one the server ignores (`/*M!…*/` on
    // MySQL, `/*!999999 …*/` on an older server): what it holds is not
    // what runs. Its content is not interpreted; the text is taken as one
    // that may change splitting.
    if (_hasConditional(sql, 0, start)) {
      return true;
    }
    final first = _word(sql, start);
    switch (first.word) {
      case 'set' || 'call' || 'execute':
      case 'if' || 'case' || 'while' || 'loop' || 'repeat' || 'for':
        return true;
      case 'begin':
        final secondAt = _skipIgnored(sql, first.end);
        if (_hasConditional(sql, first.end, secondAt)) {
          return true;
        }
        final second = _word(sql, secondAt);
        if (second.word != 'not') {
          return false;
        }
        final thirdAt = _skipIgnored(sql, second.end);
        return _hasConditional(sql, second.end, thirdAt) ||
            _word(sql, thirdAt).word == 'atomic';
      default:
        // A label: an identifier, then `:` (not `:=`).
        final end = _identifierEnd(sql, start);
        if (end == start) {
          return false;
        }
        // A word that cannot be a label starts no label, whatever follows
        // it (a hint such as `SELECT /*!40001 SQL_NO_CACHE */ …` keeps the
        // texts checked).
        if (end == first.end && _notLabels.contains(first.word)) {
          return false;
        }
        final colon = _skipIgnored(sql, end);
        if (_hasConditional(sql, end, colon)) {
          return true;
        }
        return colon < sql.length &&
            sql.codeUnitAt(colon) == 0x3a &&
            (colon + 1 == sql.length || sql.codeUnitAt(colon + 1) != 0x3d);
    }
  }

  /// The session settings that say what the server checks of a write, also right
  /// behind the version of a comment that is run (`/*!50000sql_mode`).
  static final RegExp _checks = RegExp(
    r'(?<![a-z_$])(?:foreign_key_checks|unique_checks|check_constraint_checks|sql_mode)\b',
    caseSensitive: false,
  );

  /// Whether [sql], a text [changesSplitting] or a [script], names one of
  /// [_checks]. In a transaction its connection is then not lent again: a
  /// `ROLLBACK` does not take a `SET` back, and after a deadlock, a timeout
  /// or a cancel the body cannot either, so the writes of the next user
  /// would go unchecked. Reading one in a script costs a connection, no
  /// more. MariaDB's `SET STATEMENT ... FOR` ends with its statement.
  static bool _setsChecks(String sql, {required bool script}) =>
      _checks.hasMatch(sql) && (script || !_setStatement.hasMatch(sql));

  /// The same for the time zone of the session, by which the server reads and
  /// writes each `TIMESTAMP`: those of the next user would be shifted, and
  /// nothing would say so. Outside a transaction too.
  static bool _setsTimeZone(String sql, {required bool script}) =>
      _timeZone.hasMatch(sql) && (script || !_setStatement.hasMatch(sql));

  static final RegExp _timeZone = RegExp(
    r'(?<![a-z_$])time_zone\b',
    caseSensitive: false,
  );

  /// Whether [sql] is a `USE`, or a [script] that may hold one. In a
  /// transaction its connection is then not lent again: a `ROLLBACK` does not
  /// take it back, and the tables of the next user would be those of the same
  /// name in the other database. Outside one it holds for what follows, as an
  /// application with one connection has it.
  static bool _usesDatabase(String sql, {required bool script}) {
    if (!script) {
      final start = _skipIgnored(sql, 0);
      if (!_hasConditional(sql, 0, start)) {
        return _word(sql, start).word == 'use';
      }
    }
    return _use.hasMatch(sql);
  }

  /// `USE` as a word that is not part of an index hint, also right behind the
  /// version of a comment that is run (`/*!50000USE`).
  static final RegExp _use = RegExp(
    r'(?<![a-z_$])use\b(?!\s+(?:index|key)(?![\w$\u0080-\uffff]))',
    caseSensitive: false,
  );

  static final RegExp _setStatement = RegExp(
    r'^\s*SET\s+STATEMENT\s',
    caseSensitive: false,
  );

  /// Words that cannot be a label, unquoted: the common statements, where
  /// a hint after the first word is usual. Each was refused as one
  /// (`CREATE PROCEDURE p() w: BEGIN END w`, 1064) by MySQL 8.0.46 and
  /// 8.4.13 and MariaDB 10.6.28, 11.8.9 and 12.3.3, all of which took
  /// `lbl`. Keywords that differ between servers (MySQL takes `binlog` and
  /// `backup` as labels) are left out, as is any word not verified on
  /// each of those versions: a word that can be a label somewhere would
  /// hide a label there.
  static const Set<String> _notLabels = {
    'select', 'insert', 'update', 'delete', 'replace', 'with', 'create', //
    'drop', 'alter', 'show', 'use',
  };

  /// Whether `sql[from, to)` holds the opening of a conditional comment
  /// (`/*!` or MariaDB's `/*M!`). A lowercase `/*m!` is a plain comment on
  /// both (measured on MySQL 8.4 and MariaDB 11.8: `SELECT 1 /*m!100000 ,
  /// 2 */` answers one column).
  static bool _hasConditional(String sql, int from, int to) {
    for (var i = from; i + 2 < to; i++) {
      if (sql.codeUnitAt(i) == 0x2f &&
          sql.codeUnitAt(i + 1) == 0x2a &&
          (sql.codeUnitAt(i + 2) == 0x21 ||
              (sql.codeUnitAt(i + 2) == 0x4d &&
                  i + 3 < to &&
                  sql.codeUnitAt(i + 3) == 0x21))) {
        return true;
      }
    }
    return false;
  }

  /// Whether [sql], refused by a prepare with 1295, is a kind of statement
  /// that cannot change how text splits, by its first keyword: savepoints
  /// and transaction control, table locks, XA, `HANDLER`, `CHECK TABLE`
  /// and `HELP`. MySQL 8.4 answers 1295 for `SAVEPOINT`, `RELEASE
  /// SAVEPOINT`, `ROLLBACK TO` and `START TRANSACTION`: such a text is
  /// remembered as checked rather than emptying the cache, or every nested
  /// transaction would empty it and pay its checks again. A 1295 text is one
  /// statement: the server refuses a stack it starts as a syntax error
  /// (1064) before it gets that far. `BEGIN NOT ATOMIC` is caught by
  /// [changesSplitting] before the text is checked. A conditional comment
  /// before the first keyword makes it unknown what runs: not kept.
  static bool _keepsSplitting(String sql) {
    final start = _skipIgnored(sql, 0);
    if (_hasConditional(sql, 0, start)) {
      return false;
    }
    return switch (_word(sql, start).word) {
      'savepoint' || 'release' || 'rollback' || 'start' || 'begin' => true,
      'commit' || 'lock' || 'unlock' || 'xa' || 'handler' => true,
      'check' || 'help' => true,
      _ => false,
    };
  }

  /// Where the identifier at [start] ends: letters, digits, `_` and `$`,
  /// or a backquoted name, where a doubled backquote is one inside the name
  /// (an unterminated one ends the text).
  static int _identifierEnd(String sql, int start) {
    final n = sql.length;
    if (start < n && sql.codeUnitAt(start) == 0x60) {
      var i = start + 1;
      while (i < n) {
        if (sql.codeUnitAt(i) == 0x60) {
          if (i + 1 < n && sql.codeUnitAt(i + 1) == 0x60) {
            i += 2;
            continue;
          }
          return i + 1;
        }
        i++;
      }
      return n;
    }
    var i = start;
    while (i < n) {
      final c = sql.codeUnitAt(i);
      final lower = c | 0x20;
      if ((lower >= 0x61 && lower <= 0x7a) ||
          _isDigit(c) ||
          c == 0x5f ||
          c == 0x24) {
        i++;
      } else {
        break;
      }
    }
    return i;
  }

  /// The index of the first code unit at or after [start] that is not a
  /// blank or part of a comment: `/* */`, `#` and `-- ` (MySQL wants a
  /// blank after the dashes) to the end of the line. An executable
  /// comment's opening (`/*!`, MariaDB's `/*M!`, each with an optional
  /// version) and its closing `*/` are skipped and its content read, since
  /// the server runs it: `/*!40101*/ SET` is a `SET`. An unterminated
  /// comment ends the text.
  static int _skipIgnored(String sql, int start) {
    final n = sql.length;
    var i = start;
    while (i < n) {
      final c = sql.codeUnitAt(i);
      if (_isBlank(c)) {
        i++;
      } else if (c == 0x2a && i + 1 < n && sql.codeUnitAt(i + 1) == 0x2f) {
        // The `*/` of an executable comment read into.
        i += 2;
      } else if (c == 0x2f && i + 1 < n && sql.codeUnitAt(i + 1) == 0x2a) {
        final executable = i + 2 < n && sql.codeUnitAt(i + 2) == 0x21
            ? 3
            : i + 3 < n &&
                  sql.codeUnitAt(i + 2) == 0x4d &&
                  sql.codeUnitAt(i + 3) == 0x21
            ? 4
            : 0;
        if (executable > 0) {
          i += executable;
          while (i < n && _isDigit(sql.codeUnitAt(i))) {
            i++;
          }
        } else {
          final end = sql.indexOf('*/', i + 2);
          if (end < 0) {
            return n;
          }
          i = end + 2;
        }
      } else if (c == 0x23 ||
          (c == 0x2d &&
              i + 1 < n &&
              sql.codeUnitAt(i + 1) == 0x2d &&
              (i + 2 == n || _isBlank(sql.codeUnitAt(i + 2))))) {
        final end = sql.indexOf('\n', i);
        if (end < 0) {
          return n;
        }
        i = end + 1;
      } else {
        break;
      }
    }
    return i;
  }

  static bool _isDigit(int c) => c >= 0x30 && c <= 0x39;

  static bool _isBlank(int c) => c == 0x20 || (c >= 0x09 && c <= 0x0d);

  /// The ASCII letters at [start] in lower case, and where they end.
  static ({String word, int end}) _word(String sql, int start) {
    var end = start;
    while (end < sql.length) {
      final c = sql.codeUnitAt(end) | 0x20;
      if (c < 0x61 || c > 0x7a) {
        break;
      }
      end++;
    }
    return (word: sql.substring(start, end).toLowerCase(), end: end);
  }

  /// Refuses [sql] holding several statements, as a server-side prepare
  /// does: `mysql_dart` sends a statement without bindings as text, and
  /// the client announces multi-statement support, so `SELECT 1; DROP
  /// TABLE t` used to run both (Laravel prepares it, with
  /// `ATTR_EMULATE_PREPARES => false`, and only `DB::unprepared` runs
  /// several). The first time a connection sees a text it prepares it
  /// and closes the statement at once, so no prepared statement stays on
  /// the server; the text then runs as before. A statement the prepared
  /// protocol does not support (1295) runs as text, as `pdo_mysql` falls
  /// back to emulation for it.
  Future<void> _ensureSingle(String sql, {required bool own}) async {
    final seen = _single[_connection] ??= _SingleStatements();
    if (seen.touch(sql)) {
      return;
    }
    // Behind an ALTER TABLE it is the PREPARE that waits. What a nested
    // transaction sends is refused at once.
    final mayTakeLong = !own && _mayTakeLong(sql);
    final limit = _StatementLimit(this, mayTakeLong: mayTakeLong);
    try {
      final statement = await (_isLimited(mayTakeLong: mayTakeLong)
          ? _connection.prepareWithin(
              sql,
              limit.atTurn,
              mayKill,
              more: limit.more,
            )
          : mayTakeLong
          ? _connection.prepare(sql)
          : _bounded(_connection.prepare(sql)));
      await statement.deallocate();
    } on MySQLTimeoutException catch (error) {
      if (limit.ofWork) {
        rethrow;
      }
      throw StatementTimeoutException(error.message, timeout: _queryTimeout);
    } on MySQLServerException catch (error) {
      // Several statements fail here with 1064 (a syntax error), which
      // reaches the caller as a QueryException like any refused query.
      if (error.errorCode != 1295) {
        rethrow;
      }
      // A 1295 text is one statement (a stack it starts is refused with
      // 1064 first). Of a kind that cannot change how text splits
      // ([_keepsSplitting]: a savepoint, transaction control, a lock), it
      // is remembered like a prepared one, so a nested transaction pays
      // its SAVEPOINT check once per connection. Any other may change the
      // session: not remembered, asked about every time it runs, and the
      // texts checked so far are checked again.
      if (!_keepsSplitting(sql)) {
        seen.clear();
        return;
      }
    }
    if (sql.length <= MySqlDriver.singleStatementMaxLength) {
      seen.add(sql, MySqlDriver.singleStatementCacheSize);
    }
  }

  /// [running] bounded by the client backstop, as statements are in server
  /// mode.
  Future<T> _bounded<T>(Future<T> running) {
    final timeout = _queryTimeout;
    if (timeout == null) {
      return running;
    }
    final limit = timeout + MySqlDriver.backstopGrace;
    return _connection.closingAfter(
      running,
      limit,
      () => StatementTimeoutException(
        'Statement still running $limit after it started; the '
        'connection was closed.',
        timeout: timeout,
      ),
    );
  }

  /// Runs [sql] as text, several statements included (`DB.unprepared`).
  /// A script may change the session anywhere, so the texts checked on
  /// this connection are forgotten.
  @override
  Future<void> unprepared(String sql) async {
    _ensureOpen();
    await _run(sql, const [], _nothing, checked: false);
  }

  /// How long the next statement may take because of the work it belongs to;
  /// null when that has no limit, or a longer one than [_queryTimeout], which
  /// then ends the statement: not one that [mayTakeLong]. Throws when the work
  /// was given up.
  Duration? _limit({bool mayTakeLong = false}) {
    final token = CancellationToken.current;
    if (token == null) {
      return null;
    }
    token.throwIfCancelled();
    final left = token.remaining;
    final timeout = _queryTimeout;
    final bounded = timeout != null && !mayTakeLong;
    return left == null || (bounded && left >= timeout) ? null : left;
  }

  /// Whether the client asks at the statement's turn how long it may take. In
  /// a transaction also with work that has time enough now: the statement waits
  /// for those before it, and there may be less when they are done. Throws when
  /// the work was given up.
  bool _isLimited({required bool mayTakeLong}) =>
      _limit(mayTakeLong: mayTakeLong) != null ||
      (inTransaction && CancellationToken.current?.remaining != null);

  /// Fails with [error], for a statement that is not sent because of it. In a
  /// transaction in its turn, so that it counts like the server's error when
  /// the body does not wait for it.
  Future<Never> _refuse(Object error, StackTrace stackTrace) => inTransaction
      ? _connection.refuse(error, stackTrace)
      : Future<Never>.error(error, stackTrace);

  static void _nothing(my.IResultSet _) {}

  static int _affected(my.IResultSet result) => result.affectedRows.toInt();

  /// Texts sent with bindings that hold no NUL and do not change how the
  /// server splits text ([changesSplitting]): both follow from the text
  /// alone, and an application sends the same few again and again. As many
  /// and as long as those a connection remembers ([_single]).
  static final Set<String> _plain = {};

  static void _keepPlain(String sql) {
    if (sql.length <= MySqlDriver.singleStatementMaxLength) {
      if (_plain.length >= MySqlDriver.singleStatementCacheSize) {
        _plain.clear();
      }
      _plain.add(sql);
    }
  }

  /// What [read] makes of the result of [sql]. A statement whose text is
  /// known is sent before this returns, with one future of its own.
  Future<T> _run<T>(
    String sql,
    List<Object?> bindings,
    T Function(my.IResultSet result) read, {
    bool checked = true,
    bool own = false,
    my.RowsWanted? rows,
  }) {
    // The server reads a NUL as the end of the text: SELECT 1 followed by
    // a NUL and junk answered as SELECT 1, and two INSERTs split by a NUL
    // passed the prepare check, ran the first and then failed. Refused
    // before anything is sent, on every path.
    final isPlain = bindings.isNotEmpty && _plain.contains(sql);
    if (!isPlain && sql.contains(String.fromCharCode(0))) {
      return _refuse(
        const NulInSqlException('MySQL refused SQL holding a NUL character.'),
        StackTrace.current,
      );
    }
    if (inTransaction && !own) {
      _note(sql, script: !checked);
    }
    final changes = !checked || (!isPlain && changesSplitting(sql));
    if (!isPlain && !changes && bindings.isNotEmpty) {
      _keepPlain(sql);
    }
    // Before it is sent: a cancel may come before its answer.
    if (inTransaction && _usesDatabase(sql, script: !checked)) {
      _connection.closeOnRelease = true;
    }
    if (changes) {
      if (inTransaction && _setsChecks(sql, script: !checked)) {
        _connection.closeOnRelease = true;
      }
      if (_setsTimeZone(sql, script: !checked)) {
        _connection.closeOnRelease = true;
        if (!inTransaction && checked) {
          onZoneSet();
        }
      }
    }
    // Before a turn is asked for: a value's own code (`toJson`) may start a
    // statement, which would come into it.
    final List<Object?>? values;
    try {
      if (inTransaction) {
        CancellationToken.current?.throwIfCancelled();
      }
      values = mysqlBindings(bindings);
    } catch (error, stackTrace) {
      return _refuse(error, stackTrace);
    }
    // What was checked holds for this statement only when none that waits
    // for its turn can change that: else it is looked up in its own turn.
    if (!changes && bindings.isNotEmpty) {
      return _send(sql, values, rows, read, own: own, ending: _ending);
    }
    final seen = _single[_connection] ??= _SingleStatements();
    if (!changes && seen.waiting == 0 && seen.touch(sql)) {
      return _send(sql, values, rows, read, own: own, ending: _ending);
    }
    return _runInTurn(sql, values, rows, read, checked, own, changes, seen);
  }

  Future<T> _runInTurn<T>(
    String sql,
    List<Object?>? values,
    my.RowsWanted? rows,
    T Function(my.IResultSet result) read,
    bool checked,
    bool own,
    bool changes,
    _SingleStatements seen,
  ) async {
    // In one turn: a statement called after this one (the ROLLBACK of a
    // transaction past its timeout, the SAVEPOINT of the next nested one)
    // must not run between the check and the statement.
    seen.waiting++;
    try {
      return await _connection.inOneTurn(() async {
        if (checked && (values == null || values.isEmpty)) {
          await _ensureSingle(sql, own: own);
        }
        try {
          return await _send(
            sql,
            values,
            rows,
            read,
            isScript: !checked,
            own: own,
          );
        } finally {
          // Also when it failed: a SET that fails half-way may still have
          // changed the session.
          if (changes) {
            seen.clear();
          }
        }
      });
    } finally {
      seen.waiting--;
    }
  }

  Future<T> _send<T>(
    String sql,
    List<Object?>? values,
    my.RowsWanted? rows,
    T Function(my.IResultSet result) read, {
    bool isScript = false,
    bool own = false,
    _Ending<Object?>? ending,
  }) {
    final timeout = _queryTimeout;
    final mayTakeLong = _mayTakeLong(sql, own: own);
    final bool limited;
    try {
      limited = _isLimited(mayTakeLong: mayTakeLong);
    } catch (error, stack) {
      return Future<T>.error(error, stack);
    }
    final Future<my.IResultSet> running;
    // Made where a limit asks for it: most statements have none.
    late final limit = _StatementLimit(this, mayTakeLong: mayTakeLong);
    if (!limited && (timeout == null || mayTakeLong)) {
      running = _connection.execute(
        sql,
        values,
        false,
        null,
        true,
        rows,
        isScript,
      );
    } else if (limited || !serverSide) {
      // Always with [mayKill], also for the connection's own timeout: `execute`
      // would send its KILL to whichever server answers.
      //
      // Bounded from here also where the server bounds statements: its limit
      // is the session's, and MySQL's covers SELECT only. The client sends
      // KILL QUERY and hands the connection on when the statement has
      // answered. Asked again at its turn: statements started together wait
      // for each other.
      running = _connection.executeWithin(
        sql,
        values,
        limit.atTurn,
        mayKill,
        more: limit.more,
        numbers: true,
        rows: rows,
        isScript: isScript,
      );
    } else {
      // Past the backstop the server did not stop it (an UPDATE on MySQL,
      // which bounds only SELECT, or a connection that stopped answering):
      // close this connection, which the pool then replaces, rather than a
      // KILL through a second one. In a transaction too: the server rolls it
      // back when the connection ends, and no ROLLBACK waits behind it.
      final backstop = timeout! + MySqlDriver.backstopGrace;
      running = _connection.executeClosingAfter(
        sql,
        values,
        backstop,
        () => StatementTimeoutException(
          'Statement still running $backstop after it started; the '
          'connection was closed.',
          timeout: timeout,
          isUnanswered: true,
        ),
        numbers: true,
        rows: rows,
        isScript: isScript,
      );
    }
    Object told(Object error) => switch (error) {
      _ when !limited && timeout == null => error,
      MySQLServerException(:final errorCode, :final message)
          when serverSide && MySqlDriver.isTimeoutCode(errorCode) =>
        StatementTimeoutException(message, code: errorCode, timeout: timeout),
      MySQLTimeoutException(:final message, :final isUnanswered)
          when !limit.ofWork =>
        StatementTimeoutException(
          message,
          timeout: timeout,
          isUnanswered: isUnanswered,
        ),
      _ => error,
    };
    if (ending is _Ending<T> && !ending.isTaken) {
      ending.isTaken = true;
      return running.then(
        (result) {
          final T value;
          try {
            value = read(result);
          } catch (error, stack) {
            return ending.error(error, stack);
          }
          return ending.value(value);
        },
        onError: (Object error, StackTrace stack) =>
            ending.error(told(error), stack),
      );
    }
    return running.then(
      read,
      onError: (Object error, StackTrace stack) =>
          Error.throwWithStackTrace(told(error), stack),
    );
  }

  /// Whether [sql] may rightly take longer than any limit: in a transaction,
  /// with the timeouts of the server, what the server does not end itself
  /// ([_isEndedByServer]).
  ///
  /// Of what a nested transaction sends ([own]) it is the undo, in both modes.
  /// It takes the time of what it undoes, no `KILL QUERY` ends it, and a
  /// connection closed at it would lose the outer transaction. The others have
  /// their answer at once.
  bool _mayTakeLong(String sql, {bool own = false}) =>
      inTransaction &&
      (own
          ? sql.startsWith('ROLLBACK')
          : serverSide && (_hasOwnTime || _unknown || !_isEndedByServer(sql)));

  /// Whether the server ends [sql] itself within the query timeout, so that
  /// one without an answer after it will never have one: a `SELECT`. Not a
  /// write, which MariaDB stops (`max_statement_time`) but answers only when
  /// what it wrote is undone. Of another statement nobody knows, a `CALL` or
  /// an `ALTER TABLE`, nor of one with a hint, which may give it a time of its
  /// own.
  static bool _isEndedByServer(String sql) {
    var start = _skipIgnored(sql, 0);
    while (start < sql.length && sql.codeUnitAt(start) == 0x28) {
      start = _skipIgnored(sql, start + 1);
    }
    return _read.matchAsPrefix(sql, start) != null;
  }

  static final RegExp _read = RegExp(
    r'select\b(?!\s*/\*\+)',
    caseSensitive: false,
  );

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const [],
  ]) => _select(sql, bindings, null);

  @override
  Future<List<Map<String, Object?>>> selectColumns(
    String sql,
    List<Object?> bindings,
  ) => _select(sql, bindings, MySqlRows.collect);

  Future<List<Map<String, Object?>>> _select(
    String sql,
    List<Object?> bindings,
    MySqlRows? Function(
      my.ResultColumns columns,
      my.ResultColumns? known, {
      required bool binary,
    })?
    collect,
  ) {
    if (_isOver) {
      return Future.error(_tooLate, StackTrace.current);
    }
    final known = _columns[sql];
    // Now: the list is the caller's, who may change it before the answer.
    final binary = bindings.isNotEmpty;
    return _run(
      sql,
      bindings,
      (result) => _rowsOf(_columns, sql, known, result, binary: binary),
      rows: my.RowsWanted(known: known, collect: collect),
    );
  }

  /// The rows of [result], the answer to [sql], whose columns were [known];
  /// [cache] keeps them.
  static List<Map<String, Object?>> _rowsOf(
    StatementCache<my.ResultColumns> cache,
    String sql,
    my.ResultColumns? known,
    my.IResultSet result, {
    required bool binary,
  }) {
    final columns = result.resultColumns;
    if (columns == null) {
      return <Map<String, Object?>>[];
    }
    if (!identical(columns, known)) {
      cache[sql] = columns;
    }
    if (result.collected case final MySqlRows rows) {
      return rows.rows;
    }
    // For duplicate labels keep normal map semantics: last value wins.
    return _maps(
      result,
      MySqlColumns.of(columns, binary: binary, known: known),
    );
  }

  static List<Map<String, Object?>> _maps(
    my.IResultSet result,
    MySqlColumns columns,
  ) {
    Map<String, Object?>? first;
    return [
      for (final row in result.rows)
        // A row after the first starts as a copy of it, in one block: every
        // value is then written over, and no hash table grows (#750).
        first == null
            ? first = _row(row.values, columns, <String, Object?>{})
            : _row(row.values, columns, Map<String, Object?>.of(first)),
    ];
  }

  /// A row as Laravel reads it: numbers as numbers, those of a TINYINT(1)
  /// too (not bool), and dates and times as the server's `Y-m-d H:i:s` text
  /// rather than a local-time `DateTime` (the ORM parses them as UTC).
  ///
  /// One pass over the values with the column's reader. It replaced
  /// `assoc()` + `typedAssoc()` + a third map per row, which parsed every
  /// DATETIME into a `DateTime` only to read the text back and built three
  /// 40-entry maps per row: half of the time a 1 000 x 40 result took.
  static Map<String, Object?> _row(
    List<Object?> cells,
    MySqlColumns columns,
    Map<String, Object?> values,
  ) {
    final names = columns.names;
    for (var i = 0; i < names.length; i++) {
      values[names[i]] = columns.read(i, cells[i]);
    }
    return values;
  }

  @override
  Future<int> execute(String sql, [List<Object?> bindings = const []]) {
    if (_isOver) {
      return Future.error(_tooLate, StackTrace.current);
    }
    return inTransaction
        ? _executeNoting(sql, bindings)
        : _run(sql, bindings, _affected);
  }

  /// [execute], which sees what unlocks the tables that [_note] has counted.
  Future<int> _executeNoting(String sql, List<Object?> bindings) async {
    final locks = _locks;
    final affected = await _run(sql, bindings, _affected);
    if (locks > _unlocked && _unlocksTables(sql)) {
      _unlocked = locks;
    }
    return affected;
  }

  @override
  Future<void> savepoint(String name) => _nested('SAVEPOINT', name);

  @override
  Future<void> releaseSavepoint(String name) =>
      _nested('RELEASE SAVEPOINT', name);

  @override
  Future<void> rollbackToSavepoint(String name) =>
      _nested('ROLLBACK TO SAVEPOINT', name);

  Future<void> _nested(String verb, String name) async {
    _ensureOpen();
    await _connection.inOneTurn(() => _executeNested(verb, name));
  }

  /// Whether the server has said that this transaction, which has just begun,
  /// is open: a proxy that does not pass that on says nothing by its silence.
  final bool _told;

  @override
  bool get isStillOpen => inTransaction && !_connection.mayHaveSaved;

  @override
  bool get hasEnded => _connection.hasEndedEarly;

  @override
  BodyEnds get ends => _connection.ends;

  @override
  Future<void>? settleEnds() => _connection.settleEnds();

  /// The savepoints the server took inside a transaction. Made for the first:
  /// most of these objects run one statement.
  late final Set<String> _savepoints = <String>{};

  /// Those that went when a statement such as `CREATE` committed.
  late final Set<String> _committed = <String>{};

  /// How many statements may have locked tables, and how many of them came
  /// before the last `UNLOCK TABLES`.
  int _locks = 0;
  int _unlocked = 0;

  /// Whether a statement ran that may have ended the transaction in another
  /// way than the commit of a `CREATE`, or have set the time that the server
  /// gives a statement ([_note]).
  bool _unknown = false;

  /// Whether the transaction set the time that the server gives a statement.
  bool _hasOwnTime = false;

  /// Statements that lock no tables and end a transaction, if at all, by the
  /// commit of a change of the schema.
  static const Set<String> _ordinary = {
    'select', 'insert', 'update', 'delete', 'replace', 'with', 'create', //
    'alter', 'drop', 'truncate', 'rename', 'analyze', 'optimize', 'set', //
    'show', 'describe', 'desc', 'explain', 'use', 'do', 'savepoint', 'release',
  };

  /// Remembers of [sql], a statement of the application in a transaction,
  /// what the server's answers do not tell apart from the commit of a
  /// `CREATE`. What cannot be read (a script, a procedure, a conditional
  /// comment) counts as anything.
  void _note(String sql, {required bool script}) {
    final start = _skipIgnored(sql, 0);
    final first = _word(sql, start);
    if (script || _hasConditional(sql, 0, start)) {
      _unknown = true;
    } else if (sql.startsWith('(', start)) {
      // Only a query starts so, as the union of the query builder does.
    } else if (first.word == 'lock' || first.word == 'flush') {
      _locks++;
    } else if (first.word == 'set') {
      // MariaDB's SET STATEMENT … FOR runs another statement. With autocommit
      // off a transaction is open again after any other, also after an error
      // that ended the one before.
      final next = _skipIgnored(sql, first.end);
      final text = sql.toLowerCase();
      if (_hasConditional(sql, first.end, next) ||
          _word(sql, next).word == 'statement' ||
          text.contains('autocommit')) {
        _unknown = true;
      }
      if (text.contains('max_execution_time') ||
          text.contains('max_statement_time')) {
        _hasOwnTime = true;
      }
    } else if (first.word != 'unlock' && !_ordinary.contains(first.word)) {
      _unknown = true;
    }
  }

  static bool _unlocksTables(String sql) {
    final start = _skipIgnored(sql, 0);
    final first = _word(sql, start);
    final next = _skipIgnored(sql, first.end);
    return first.word == 'unlock' &&
        !_hasConditional(sql, 0, next) &&
        _word(sql, next).word.startsWith('table');
  }

  /// Sends [verb] for the nested `DatabaseManager.transaction` whose savepoint
  /// is [name].
  ///
  /// `CREATE`, `ALTER`, `DROP` and the like commit, and every savepoint goes
  /// with it. The server then takes a `SAVEPOINT` and forgets it at once, runs
  /// what follows on its own, and refuses the `RELEASE` (1305). So a nested
  /// transaction opens the outer one again first, whose `COMMIT` or
  /// `ROLLBACK` is still to come; and one that has committed that way has
  /// nothing left to release. Its `ROLLBACK TO` is sent and fails: that can no
  /// longer be done.
  ///
  /// Only where it is known that such a statement committed. Else all three
  /// are sent and the 1305 tells the application: the server may have rolled
  /// back at an error, or `START TRANSACTION` would unlock tables. With
  /// autocommit off there is always a transaction to have savepoints in.
  Future<void> _executeNested(String verb, String name) async {
    final sql = '$verb $name';
    Future<int> send(String sql) => _run(sql, const [], _affected, own: true);
    final known = _told && _locks == _unlocked && !_unknown;
    final committed =
        known &&
        _connection.autocommit &&
        !_connection.transactionOpen &&
        !_connection.transactionInDoubt;
    if (committed) {
      _committed.addAll(_savepoints);
      _savepoints.clear();
    }
    switch (verb) {
      case 'SAVEPOINT':
        if (committed) {
          await send('START TRANSACTION');
        }
        await send(sql);
        _committed.remove(name);
        if (_connection.transactionOpen) {
          _savepoints.add(name);
        }
      case 'RELEASE SAVEPOINT' when known && _committed.contains(name):
        if (_connection.transactionInDoubt) {
          // Something failed since, and only an answer without an error says
          // whether the transaction opened after the commit is still there.
          await send('DO 0');
        }
        if (_connection.transactionInDoubt) {
          await send(sql);
          return;
        }
        _committed.remove(name);
      default:
        await send(sql);
    }
  }

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const [],
  ]) => _isOver
      ? Future.error(_tooLate, StackTrace.current)
      : _run(sql, bindings, _insertedId);

  static Object? _insertedId(my.IResultSet result) {
    final id = result.lastInsertID;
    if (id == BigInt.zero) {
      return null;
    }
    // Above 2^63 - 1, in a BIGINT UNSIGNED, as a read of the column gives it.
    return id.isValidInt ? id.toInt() : id;
  }
}

/// Where `DB_QUERY_TIMEOUT` is enforced on MySQL and MariaDB
/// ([MySqlDriver.statementTimeoutMode]).
enum StatementTimeoutMode {
  /// By the server (`max_execution_time` / `max_statement_time`), with a
  /// client backstop.
  server,

  /// By the client, as before: `mysql_dart` sends `KILL QUERY` through a
  /// second connection.
  client,
}

/// A statement stopped for running past `DB_QUERY_TIMEOUT`: by the server
/// ([code] 3024 on MySQL, 1969 on MariaDB), by the client in
/// [StatementTimeoutMode.client] or by the client backstop, which closes the
/// connection ([code] null for both). It reaches the application as the
/// [QueryException.previous] of the failed query, and is never retried.
final class StatementTimeoutException implements Exception {
  /// A statement that ran past [timeout].
  const StatementTimeoutException(
    this.message, {
    this.code,
    this.timeout,
    this.isUnanswered = false,
  });

  /// What the server (or the client) said.
  final String message;

  /// The server's error code, or null when the client stopped it.
  final int? code;

  /// The configured `DB_QUERY_TIMEOUT`.
  final Duration? timeout;

  /// Whether the server never said that it stopped the statement: it may still
  /// run, and a write outside a transaction may be saved.
  final bool isUnanswered;

  @override
  String toString() =>
      'StatementTimeoutException${code == null ? '' : ' [$code]'}: $message';
}

/// The texts one connection checked as a single statement, most recently
/// used last ([_MySqlExecutor._ensureSingle]).
final class _SingleStatements {
  final LinkedHashSet<String> _texts = LinkedHashSet<String>();

  /// The statements in their turn or waiting for it that may change what
  /// the texts are worth: a `SET`, or a text not checked yet.
  int waiting = 0;

  /// Whether [sql] was checked; it becomes the most recently used.
  bool touch(String sql) {
    if (!_texts.remove(sql)) {
      return false;
    }
    _texts.add(sql);
    return true;
  }

  /// Remembers [sql], dropping the least recently used past [capacity].
  void add(String sql, int capacity) {
    _texts.add(sql);
    if (_texts.length > capacity) {
      _texts.remove(_texts.first);
    }
  }

  /// Forgets every text.
  void clear() => _texts.clear();

  /// How many texts are remembered.
  int get length => _texts.length;
}
