import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha1;
import 'package:meta/meta.dart';

import 'package:postgres/postgres.dart' as pg;
import 'package:stack_trace/stack_trace.dart' show Chain, Trace;

import '../foundation/cancellation.dart';
import '../foundation/container.dart';
import '../foundation/diagnosis_line.dart';
import '../foundation/env.dart';
import '../foundation/exceptions.dart';
import '../foundation/shared_result.dart';
import 'advisory_lock.dart';
import 'body_ends.dart';
import 'column_rows.dart';
import 'connection_waits.dart';
import 'database_config.dart';
import 'postgres/pg_alarm.dart';
import 'postgres/pg_auth.dart';
import 'postgres/pg_client.dart';
import 'postgres/pg_connection.dart';
import 'postgres/pg_errors.dart' show hasNoConnectionLeft, pgNotSentAgain;
import 'postgres/pg_pool.dart';
import 'postgres/pg_shared_reads.dart';
import 'postgres/pg_writer.dart';
import 'query_executor.dart';
import 'savepoint_executor.dart';
import 'transaction_level.dart';

/// SSL modes exposed without leaking the `postgres` package type.
enum PostgresSslMode {
  /// No TLS (`DB_SSLMODE=disable`), for a local or private network.
  disable,

  /// TLS without checking the certificate (`require`).
  require,

  /// TLS with the certificate and host name checked (`verify-full`).
  verifyFull,
}

/// Which code speaks to PostgreSQL for the queries of a [PostgresDriver].
enum PostgresClient {
  /// Daravel's own (`DB_PGSQL_CLIENT=daravel`).
  daravel,

  /// `package:postgres` (`DB_PGSQL_CLIENT=package`).
  package,
}

/// PostgreSQL driver (pure Dart, pooled).
///
/// Queries and transactions go through a connection of Daravel's own, or
/// through `package:postgres` when [client] says so; `listen` and the
/// migration lock always use the package.
///
/// SQL handed to this driver must already use `$n` placeholders (the query
/// grammar emits them; raw SQL is expanded by `SqlBindings`). Transactions
/// run on a dedicated pooled connection; the executor passed to the callback
/// is the only object that may issue queries inside the transaction.
///
/// Pool connections opened on demand: the first connection is opened
/// detached (`DatabaseManager`, Review #149), but a further connection the
/// pool opens under load is opened by the query that needed it, in that
/// query's zone (a request's, a job's). The driver touches neither the
/// container nor the log on that path, so no request scope or `request_id`
/// is kept by the connection; an error its socket raises later that the
/// client package leaves unhandled would reach that zone's error handler.
final class PostgresDriver
    implements
        NotifyingDriver,
        PoolReportingDriver,
        SessionTerminatingDriver,
        AdvisoryLockingDriver,
        QueryErrors,
        UnreachableErrors,
        ColumnSelect,
        EndsQueries,
        MissingTableErrors,
        PoolWaitTeller,
        UnpreparedExecutor {
  /// SQLSTATE 23505 (`unique_violation`), as Laravel checks it.
  @override
  bool isUniqueConstraintError(Object error) =>
      error is pg.ServerException && error.code == '23505';

  /// SQLSTATE 42P01 (`undefined_table`) that names [table]. The words around
  /// the name depend on the server's language. A query that names a table its
  /// `FROM` does not have gets the same code from another routine.
  @override
  bool isMissingTableError(Object error, String table) =>
      error is pg.ServerException &&
      error.code == '42P01' &&
      error.routineName != 'errorMissingRTE' &&
      !table.contains('.') &&
      RegExp('(?<![\\w.\$])${RegExp.escape(table)}(?![\\w.\$])')
          .hasMatch(error.message);

  /// A pooled PostgreSQL connection; usually made by [PostgresDriver.fromConfig]
  /// from the `DB_*` settings.
  PostgresDriver({
    required this.host,
    required this.database,
    this.port = 5432,
    this.username,
    this.password,
    this.name = 'pgsql',
    this.maxConnections = 10,
    this.sslMode = .disable,
    this.connectTimeout = const Duration(seconds: 10),
    this.queryTimeout = const Duration(seconds: 30),
    this.applicationName = 'daravel',
    this.searchPath = const <String>[],
    this.idleTransactionTimeout,
    this.securityContext,
    PostgresClient? client,
    this.statementCacheSize = defaultStatementCacheSize,
    this.sharedReads = 0,
    this.requireAuth,
  }) : client = client ?? clientOf(Platform.environment['DB_PGSQL_CLIENT']) {
    if (requireAuth != null && this.client == PostgresClient.package) {
      throw const ConfigException(
        'DB_REQUIRE_AUTH needs the client of Daravel, and '
        'DB_PGSQL_CLIENT=package turns that off: package:postgres answers '
        'whatever the server asks for. Remove one of the two.',
      );
    }
  }

  /// How the server may ask for the password (`DB_REQUIRE_AUTH`), by the names
  /// of libpq's `require_auth`: `scram-sha-256`, `md5`, `password` (in clear
  /// text), `none` (it asks for nothing). Another way ends the connection
  /// before the password is used.
  ///
  /// Null for `scram-sha-256`, `md5` and `none`, and `password` only over TLS,
  /// to a loopback address or through a Unix socket. [PostgresClient.package]
  /// checks none of this: with it, a list is a [ConfigException].
  final Set<String>? requireAuth;

  /// Reads `DB_REQUIRE_AUTH`, names separated by commas; unset or empty is
  /// null. A name it does not know, or no name, is a [ConfigException].
  static Set<String>? requireAuthOption(Object? value) {
    final text = '${value ?? ''}'.trim();
    if (text.isEmpty) {
      return null;
    }
    final names = {
      for (final name in text.split(','))
        if (name.trim() case final name when name.isNotEmpty)
          name.toLowerCase(),
    };
    for (final name in names) {
      if (!PgAuthPolicy.methods.contains(name)) {
        throw ConfigException(
          'DB_REQUIRE_AUTH "$name" is not a login this driver knows: use one '
          'or more of ${PgAuthPolicy.methods.join(', ')}, separated by commas.',
        );
      }
    }
    if (names.isEmpty) {
      throw ConfigException(
        'DB_REQUIRE_AUTH "$value" names no login: use one or more of '
        '${PgAuthPolicy.methods.join(', ')}, or leave it unset.',
      );
    }
    return names;
  }

  /// What a connection of `package:postgres` that Daravel opens beside the
  /// pool asks of the server's login: the same as the pool.
  PgAuthPolicy? get _loginPolicy => client == PostgresClient.package
      ? null
      : PgAuthPolicy.of(_endpoint, _pgSslMode, requireAuth);

  /// The code its queries go through. Without one given, `DB_PGSQL_CLIENT` of
  /// the environment, else [PostgresClient.daravel].
  final PostgresClient client;

  /// [statementCacheSize] when nothing else is set.
  static const int defaultStatementCacheSize = 100;

  /// How many prepared statements each connection keeps on the server
  /// (`DB_STATEMENT_CACHE_SIZE`), 0 for none. Only [PostgresClient.daravel]
  /// keeps any, and only on a connection that has its backend to itself: none
  /// behind a pooler such as PgBouncer.
  final int statementCacheSize;

  /// Reads `DB_STATEMENT_CACHE_SIZE`: unset or empty is
  /// [defaultStatementCacheSize]. What is not a whole number from 0 on throws
  /// a [ConfigException].
  static int statementCacheSizeOption(Object? value) {
    final text = '${value ?? ''}'.trim();
    final size = text.isEmpty ? defaultStatementCacheSize : int.tryParse(text);
    if (size == null || size < 0) {
      throw ConfigException(
        'DB_STATEMENT_CACHE_SIZE "$value" is not a number of statements: use a '
        'whole number, or 0 to keep none.',
      );
    }
    return size;
  }

  /// How many short reads may use one connection at once
  /// (`DB_PGSQL_SHARED_READS`), when every connection of the pool is taken.
  /// Less than 2, the default, gives each query a connection to itself. Only
  /// [PostgresClient.daravel] shares. A read then waits for those before it on
  /// its connection, 50 milliseconds at most behind a slow one while statements
  /// on another end sooner: that one is cancelled, which undoes it, and runs
  /// once more after them, alone. A connection that is lost without a word
  /// fails all of them.
  ///
  /// Shared is only what looks harmless: one plain `SELECT` outside a
  /// transaction, without a lock and with no call but of well-known functions
  /// of PostgreSQL, that was short the last time it ran. Functions behind a
  /// view, an operator, a cast or `row.function` are not seen, nor one of your
  /// own with the name of a well-known one (`lower(integer)`): leave this off
  /// when volatile ones are there.
  ///
  /// [PostgresDriver.fromConfig] takes [DatabaseConfig.defaultSharedReads] when
  /// the connection does not say.
  final int sharedReads;

  /// Reads `DB_PGSQL_SHARED_READS`: unset or empty is [orElse]. What is not a
  /// whole number from 0 on throws a [ConfigException].
  static int sharedReadsOption(Object? value, {int orElse = 0}) {
    final text = '${value ?? ''}'.trim();
    final reads = text.isEmpty ? orElse : int.tryParse(text);
    if (reads == null || reads < 0) {
      throw ConfigException(
        'DB_PGSQL_SHARED_READS "$value" is not a number of reads: use a whole '
        'number, or 0 to give each query a connection to itself.',
      );
    }
    return reads;
  }

  /// Reads `DB_PGSQL_CLIENT`. Another value than the two throws a
  /// [ConfigException].
  static PostgresClient clientOf(Object? value) =>
      switch ('${value ?? ''}'.trim().toLowerCase()) {
        '' || 'daravel' => PostgresClient.daravel,
        'package' => PostgresClient.package,
        _ => throw ConfigException(
          'DB_PGSQL_CLIENT "$value" is not a PostgreSQL client: use daravel '
          'or package.',
        ),
      };

  bool _caAlone = false;

  /// Receives each wait for a pooled connection (`db_pool_wait_seconds`),
  /// and makes [poolUsage] count the connections (#689);
  /// [PostgresDriver.fromConfig] sets the application's (`PoolWaitMetrics`,
  /// bound while /metrics is enabled) before the driver connects. The
  /// framework's own wiring, not public API. With it, every query asks the
  /// pool for its connection itself, to see the wait, as queries already
  /// did while a [PoolWaitProbe] listener or the handler limit
  /// ([ConnectionWaits]) wanted it; null counts nothing.
  ///
  /// Either way a statement behaves the same: one that leaves a transaction
  /// open (`DB.unprepared('BEGIN')`) throws the pool's `PgException`, and
  /// its connection is closed, rolling the transaction back.
  @internal
  void Function(Duration waited)? poolWaits;

  /// Queries and transactions that asked the pool for a connection and
  /// are not done ([_lent] of them have one).
  int _inFlight = 0;
  int _lent = 0;

  /// What comes behind the query that is being asked ([_onReady] takes it).
  QueryEnding<Object?>? _ending;

  @override
  @internal
  set ending(QueryEnding<Object?>? ending) => _ending = ending;

  /// Those of [_inFlight] that have a connection together with others.
  int _sharing = 0;

  /// Reads that shared a connection which the server ended before it came to
  /// them, and that were sent once more.
  int _sentAgain = 0;

  @override
  void Function(Duration waited)? queryWaited;

  /// Connections lent out and queries waiting; null without [poolWaits]
  /// (the pool's own `execute` shows neither) or while not connected. The
  /// pool does not say how many connections it holds open, so `idle` is
  /// null.
  @override
  PoolUsage? poolUsage() => poolWaits == null || _pool == null
      ? null
      : PoolUsage(
          inUse:
              _lent +
              switch (_pool) {
                final PgWirePool pool => pool.lines,
                _ => 0,
              },
          waiting: _inFlight - _lent - _sharing,
          readsSentAgain: sharedReads > 1 ? _sentAgain : null,
        );

  /// The driver for a configured connection (`DB_HOST`, `DB_PORT`,
  /// `DB_POOL_SIZE`, `DB_SSLMODE`, ...), as a `DatabaseDriverFactory`:
  /// `withDatabaseDriver('pgsql', PostgresDriver.fromConfig)`.
  ///
  /// `DB_SSLMODE` is read by [sslModeFor]; a value it does not know exactly
  /// is reported once, at boot, through [onWarning] (standard error by
  /// default), and so is a server that refuses to identify a session
  /// ([sessionIds]), once per SQLSTATE, when a connection opens. `DB_SSLROOTCERT`,
  /// `DB_SSLCERT` and `DB_SSLKEY` (or `?sslrootcert=`, `?sslcert=`,
  /// `?sslkey=` in `DB_URL`) are read by [securityContextOf], as Laravel's
  /// `PostgresConnector` passes them to libpq.
  factory PostgresDriver.fromConfig(
    String name,
    ConnectionConfig connection, {
    void Function(String message)? onWarning,
  }) {
    final ssl = sslModeFor(connection);
    final void Function(String) warn = onWarning ?? stderr.writeln;
    if (ssl.warning case final warning?) {
      warn('[$name] $warning');
    }
    final rootCert = _path(connection.options['sslrootcert']);
    return PostgresDriver(
        securityContext: ssl.mode == PostgresSslMode.disable
            ? null
            : securityContextOf(
                rootCert: rootCert,
                cert: _path(connection.options['sslcert']),
                key: _path(connection.options['sslkey']),
              ),
        name: name,
        host: connection.host ?? '127.0.0.1',
        port: connection.port ?? 5432,
        database: connection.database,
        username: connection.username,
        password: connection.password,
        maxConnections:
            DatabaseConfig.poolSizeOption(
              connection.options['pool'],
              connection: name,
            ) ??
            10,
        sslMode: ssl.mode,
        connectTimeout:
            timeoutOption(
              connection.options['connect_timeout'],
              const Duration(seconds: 10),
            ) ??
            noTimeout,
        queryTimeout:
            timeoutOption(
              connection.options['query_timeout'],
              const Duration(seconds: 30),
            ) ??
            noTimeout,
        searchPath: parseSearchPath(connection.options['search_path']),
        idleTransactionTimeout: idleTransactionTimeoutOption(
          connection.options['idle_transaction_timeout'],
        ),
        sharedReads: sharedReadsOption(
          connection.options['shared_reads'],
          orElse:
              clientOf(connection.options['client']) == PostgresClient.daravel
              ? DatabaseConfig.defaultSharedReads(
                  Container.currentOrNull?.tryMake<Env>(),
                  setting: 'DB_PGSQL_SHARED_READS',
                )
              : 0,
        ),
        client: switch (connection.options['client']) {
          null => null,
          final value => clientOf(value),
        },
        statementCacheSize: statementCacheSizeOption(
          connection.options['statement_cache_size'],
        ),
        requireAuth: requireAuthOption(connection.options['require_auth']),
      )
      .._warn = warn
      .._caAlone = _checksForCaAlone(connection)
      ..poolWaits = Container.currentOrNull
          ?.tryMake<PoolWaitMetrics>()
          ?.forConnection(name);
  }

  /// [sslModeOf] for [connection]'s `sslmode`, also refusing `require` with
  /// `DB_SSLROOTCERT`: libpq checks the certificate's chain for that pair
  /// (as `verify-ca`), and the `postgres` package cannot check a chain
  /// without the host name. Rather than check less than asked, or more
  /// (a host the certificate does not name would stop connecting), it is
  /// a [ConfigException] naming both ways out.
  ///
  /// A CA without a mode is [PostgresSslMode.verifyFull], as on MySQL: who
  /// names one wants the server checked. `disable` said openly stays none,
  /// and so does a Unix socket, which has no TLS.
  static ({PostgresSslMode mode, String? warning}) sslModeFor(
    ConnectionConfig connection,
  ) {
    final ssl = sslModeOf(connection.options['sslmode']);
    final hasCa = _path(connection.options['sslrootcert']) != null;
    if (_checksForCaAlone(connection)) {
      return (mode: PostgresSslMode.verifyFull, warning: null);
    }
    if (ssl.mode == PostgresSslMode.require && hasCa) {
      throw const ConfigException(
        'DB_SSLMODE=require with DB_SSLROOTCERT: libpq would check the server '
        'certificate against that CA, and this driver cannot check it '
        'without the host name. Use DB_SSLMODE=verify-full to check it, or '
        'remove DB_SSLROOTCERT to encrypt without checking.',
      );
    }
    return ssl;
  }

  /// Whether the CA of [connection] is all that asks for TLS.
  static bool _checksForCaAlone(ConnectionConfig connection) =>
      _path(connection.options['sslrootcert']) != null &&
      _path(connection.options['sslmode']) == null &&
      !(connection.host ?? '').startsWith('/');

  /// [error] of a connection that has TLS for its CA alone
  /// ([_checksForCaAlone]), saying so when the TLS is what failed: until
  /// 1.31 such a connection had none.
  static Object _explained(Object error) {
    const why =
        ' TLS is on because DB_SSLROOTCERT is set without DB_SSLMODE, which '
        'checks the server as verify-full. DB_SSLMODE=disable connects '
        'without TLS.';
    return switch (error) {
      HandshakeException(:final message, :final osError) => HandshakeException(
        '$message$why',
        osError,
      ),
      pg.PgException(:final message, :final severity)
          when error is pg.BadCertificateException ||
              (error is! pg.ServerException &&
                  message.contains('does not support SSL')) =>
        pg.PgException('$message$why', severity: severity),
      _ => error,
    };
  }

  static String? _path(Object? value) {
    final path = value?.toString().trim();
    return path == null || path.isEmpty ? null : path;
  }

  /// The TLS context for [rootCert] (the CA that signed the server's
  /// certificate, in place of the system's), and [cert] with [key] (a
  /// client certificate), all PEM file paths; `null` when none is given,
  /// so the system's CAs apply. A file that cannot be read, or a [cert]
  /// without its [key], throws a [ConfigException] naming the setting.
  static SecurityContext? securityContextOf({
    String? rootCert,
    String? cert,
    String? key,
  }) {
    if (rootCert == null && cert == null && key == null) {
      return null;
    }
    if ((cert == null) != (key == null)) {
      throw const ConfigException(
        'DB_SSLCERT and DB_SSLKEY go together: a client certificate needs '
        'its private key.',
      );
    }
    final context = SecurityContext(withTrustedRoots: rootCert == null);
    void load(String setting, String path, void Function(String) use) {
      try {
        use(path);
      } on Object catch (error) {
        throw ConfigException('$setting "$path" cannot be read: $error');
      }
    }

    if (rootCert != null) {
      load('DB_SSLROOTCERT', rootCert, context.setTrustedCertificates);
    }
    if (cert != null && key != null) {
      load('DB_SSLCERT', cert, context.useCertificateChain);
      load('DB_SSLKEY', key, context.usePrivateKey);
    }
    return context;
  }

  /// The TLS context of every connection: the CA of `DB_SSLROOTCERT` and
  /// the client certificate of `DB_SSLCERT`/`DB_SSLKEY`; `null` for the
  /// system's CAs and no client certificate.
  final SecurityContext? securityContext;

  pg.SslMode get _pgSslMode => switch (sslMode) {
    .disable => pg.SslMode.disable,
    .require => pg.SslMode.require,
    .verifyFull => pg.SslMode.verifyFull,
  };

  /// How `DB_SSLMODE` (any case, `-` or `_`) maps to a [PostgresSslMode],
  /// with libpq's names:
  ///
  /// - unset, `disable`: no TLS ([sslModeFor] reads unset with a CA as
  ///   `verify-full`).
  /// - `require`: TLS without checking the certificate.
  /// - `verify-full` and `verify-ca`: TLS with the certificate and host
  ///   name checked. The `postgres` package has no chain-only check, so
  ///   `verify-ca` is as strict as `verify-full`, with a `warning`.
  /// - `prefer`, `allow`: no TLS, as before, with a `warning` that names
  ///   the value and the modes that encrypt. libpq tries TLS first for
  ///   `prefer`; this driver cannot fall back, so turning TLS on would cut
  ///   off servers without it.
  ///
  /// Any other value throws a [ConfigException] naming the six modes: a
  /// typo such as `required` used to mean no TLS with only a warning, and
  /// a misspelt `verify-…` a guess.
  static ({PostgresSslMode mode, String? warning}) sslModeOf(Object? sslmode) {
    final raw = '${sslmode ?? ''}'.trim();
    final mode = raw.toLowerCase().replaceAll('_', '-');
    return switch (mode) {
      '' || 'disable' => (mode: PostgresSslMode.disable, warning: null),
      'require' => (mode: PostgresSslMode.require, warning: null),
      // `verifyFull`, the enum's own name, read in any case.
      'verify-full' ||
      'verifyfull' => (mode: PostgresSslMode.verifyFull, warning: null),
      'verify-ca' => (
        mode: PostgresSslMode.verifyFull,
        warning:
            'DB_SSLMODE "verify-ca" checks the host name too, as '
            'verify-full (the PostgreSQL client has no chain-only check).',
      ),
      'prefer' || 'allow' => (
        mode: PostgresSslMode.disable,
        warning:
            'DB_SSLMODE "$raw" does not encrypt the connection to PostgreSQL '
            '(no TLS). Use require (encrypted) or verify-full (encrypted and '
            'checked); disable to silence this warning.',
      ),
      _ => throw ConfigException(
        'DB_SSLMODE "$raw" is not a PostgreSQL SSL mode: use disable, allow, '
        'prefer, require, verify-ca or verify-full.',
      ),
    };
  }

  /// `DB_SEARCH_PATH` (`billing, hr, public`), as Laravel's
  /// `ParsesSearchPath`: names separated by commas or spaces, quotes dropped.
  static List<String> parseSearchPath(Object? value) => value is String
      ? [for (final m in RegExp(r'''[^\s,"']+''').allMatches(value)) m[0]!]
      : const <String>[];

  /// `set search_path to ...` as `PostgresConnector` quotes it.
  static String searchPathStatement(List<String> schemas) =>
      'set search_path to "${schemas.join('", "')}"';

  /// What `DB_QUERY_TIMEOUT=0` means for a driver whose timeout cannot be
  /// absent: longer than any deployment.
  static const Duration noTimeout = Duration(days: 365);

  /// A timeout option in seconds (`DB_QUERY_TIMEOUT`, `DB_CONNECT_TIMEOUT`):
  /// unset means [fallback], `0` means none (`null`).
  static Duration? timeoutOption(Object? value, Duration fallback) {
    final seconds = switch (value) {
      final int n => n,
      final String s => int.tryParse(s),
      _ => null,
    };
    if (seconds == null) {
      return fallback;
    }
    return seconds <= 0 ? null : Duration(seconds: seconds);
  }

  /// `DB_IDLE_TRANSACTION_TIMEOUT` in seconds: unset, unreadable or `0`
  /// mean none.
  static Duration? idleTransactionTimeoutOption(Object? value) =>
      timeoutOption(value, Duration.zero) == Duration.zero
      ? null
      : timeoutOption(value, Duration.zero);

  /// `SET idle_in_transaction_session_timeout` for [timeout], in
  /// milliseconds as the server takes it.
  static String idleTransactionStatement(Duration timeout) =>
      'set idle_in_transaction_session_timeout = ${timeout.inMilliseconds}';

  /// The server host.
  final String host;

  /// The server port (5432).
  final int port;

  /// The database name.
  final String database;

  /// The user name.
  final String? username;

  /// The password.
  final String? password;

  /// The most connections the pool opens (`DB_POOL_SIZE`).
  final int maxConnections;

  /// Whether and how TLS is used (`DB_SSLMODE`).
  final PostgresSslMode sslMode;

  /// How long to wait for a connection (`DB_CONNECT_TIMEOUT`).
  final Duration connectTimeout;

  /// How long one statement may run (`DB_QUERY_TIMEOUT`).
  final Duration queryTimeout;

  /// The `application_name` the server shows in `pg_stat_activity`. Each
  /// connection adds a tag of its own (`daravel #1f2e3d4c5b6a`), which
  /// tells its session apart from the others ([sessionIds]).
  final String applicationName;

  /// Set on every connection of the pool; the server's default when empty.
  final List<String> searchPath;

  /// `idle_in_transaction_session_timeout` of every connection of the pool
  /// (`DB_IDLE_TRANSACTION_TIMEOUT`): the server ends a session that stays
  /// idle inside a transaction this long, rolling it back. `null` keeps the
  /// server's setting.
  final Duration? idleTransactionTimeout;

  /// The session ids of the open connections, the pool's and the LISTEN
  /// ones, for [sessionIds].
  final Map<PgConnection, String> _backends = <PgConnection, String>{};

  static final Random _tags = Random.secure();

  /// Each physical connection's tagged `application_name`
  /// ([_taggedName]): a session reset (`DISCARD ALL`, then `onOpen` once
  /// more) sets the same one again, so the id reported stays its id.
  final Expando<String> _names = Expando<String>('application_name');

  /// [applicationName] and a tag of 12 hex digits, cut to the 63 bytes the
  /// server keeps. The server rewrites anything but printable ASCII (to `?`,
  /// or `\xc3` since PostgreSQL 16), so the name read back would never be the
  /// one set: such a character is a `?` here already.
  String _taggedName() {
    final tag =
        ' #${[for (var i = 0; i < 6; i++) _tags.nextInt(256).toRadixString(16).padLeft(2, '0')].join()}';
    final name = applicationName.replaceAll(
      RegExp(r'[^\x20-\x7e]', unicode: true),
      '?',
    );
    return '${name.substring(0, min(name.length, 63 - tag.length))}$tag';
  }

  /// Runs between the statement that sets a connection's tagged name and
  /// the one that reads its backend back ([_identify]), with a way to run
  /// SQL on that connection, in tests: a transaction pooler may hand the
  /// second statement to another backend.
  @visibleForTesting
  static Future<void> Function(Future<void> Function(String sql) run)?
  debugAfterNaming;

  /// Tags [connection]'s `application_name` and lists its session: the
  /// backend pid, the backend's start and the name, as the server keeps
  /// them, so that [terminateSession] ends that session only.
  ///
  /// A server that refuses one of the statements, with whatever SQLSTATE (a
  /// role without the privilege, a proxy, a statement cancelled in time),
  /// leaves the session unlisted, and so never ended; the connection is
  /// used all the same, and [_tellRefusal] says so.
  Future<void> _identify(PgConnection connection) async {
    try {
      await _tagAndRead(connection);
    } on pg.ServerException catch (error) {
      if (error.severity != pg.Severity.error ||
          !connection.isOpen ||
          !connection.isIdle) {
        // Closed, or left inside a transaction: not one to use.
        rethrow;
      }
      _backends.remove(connection);
      _tellRefusal(error);
    }
  }

  /// Where [_tellRefusal] writes: [PostgresDriver.fromConfig]'s
  /// `onWarning`. Not the application's log: a connection may open in a
  /// request's zone (the class says more).
  void Function(String message) _warn = stderr.writeln;

  /// The SQLSTATEs [_tellRefusal] told, at most [_maxRefusalsTold].
  final Set<String?> _refusalsTold = <String?>{};
  static const int _maxRefusalsTold = 5;

  /// Tells a refusal of [_identify], once per SQLSTATE: a statement
  /// cancelled once must not hide a missing privilege found later.
  void _tellRefusal(pg.ServerException error) {
    if (_refusalsTold.length >= _maxRefusalsTold ||
        !_refusalsTold.add(error.code)) {
      return;
    }
    final reason = const LineSplitter().convert(error.message).firstOrNull;
    try {
      _warn(
        '[$name] PostgreSQL refused a statement that identifies the session '
        '(${error.code}: ${reason ?? ''}). The connection works without it, '
        'but a session that is not identified is not ended when its worker '
        'crashes or is killed: its transactions and locks stay until the '
        'server ends it (DB_IDLE_TRANSACTION_TIMEOUT) or the process exits.',
      );
    } catch (_) {
      // Nobody to tell: advice only, the connection works.
    }
  }

  Future<void> _tagAndRead(PgConnection connection) async {
    final tagged = _names[connection.identity] ??= _taggedName();
    await connection.execute(
      r"SELECT set_config('application_name', $1, false)",
      [tagged],
    );
    await debugAfterNaming?.call((sql) => connection.execute(sql, const []));
    final row = (await connection.select(
      'SELECT pid, extract(epoch from backend_start)::text AS started, '
      'application_name AS name FROM pg_stat_activity '
      'WHERE pid = pg_backend_pid()',
      const [],
    )).firstOrNull;
    if (row == null || row.length < 3 || row['name'] != tagged) {
      // A server that does not show its own backend (a compatible server,
      // a proxy), or a backend read back under another name than the tag
      // just set (a transaction pooler handed the read to another
      // backend): the session is not known, and so never ended.
      _backends.remove(connection);
      return;
    }
    if (row['pid'] case final int pid) {
      connection.backendIs(pid);
    }
    final known = _backends.containsKey(connection);
    _backends[connection] = '${row['pid']}:${row['started']}:$tagged';
    if (!known) {
      unawaited(
        connection.closed.whenComplete(() => _backends.remove(connection)),
      );
    }
  }

  @override
  final String name;

  PgPool? _pool;

  /// The pool [connect] is opening; [close] lets it go, and [connect]
  /// closes it when it arrives.
  PgPool? _opening;

  /// The socket file when [host] is a path (`/cloudsql/project:region:db`),
  /// as libpq and Laravel read it: a directory gets `.s.PGSQL.<port>`
  /// appended. `null` for TCP hosts.
  String? get unixSocketPath {
    if (!host.startsWith('/')) {
      return null;
    }
    final file = '.s.PGSQL.$port';
    if (host.endsWith('/$file')) {
      return host;
    }
    return host.endsWith('/') ? '$host$file' : '$host/$file';
  }

  @override
  SqlDialect get dialect => SqlDialect.postgres;

  @override
  bool get isConnected => _pool != null;

  /// SQLSTATE codes that make a transaction worth retrying.
  static const Set<String> retryableCodes = {'40P01', '40001'};

  /// Whether [error] is a deadlock / serialization failure.
  static bool isRetryable(Object error) =>
      error is pg.ServerException && retryableCodes.contains(error.code);

  /// The SQLSTATE codes of a server that is going, coming or full: `57P01`
  /// admin_shutdown (also `pg_terminate_backend`), `57P02` crash_shutdown,
  /// `57P03` cannot_connect_now (it starts, or recovers) and `53300`
  /// too_many_connections (the server's limit, a role's or a database's).
  static const Set<String> unreachableCodes = {
    '57P01',
    '57P02',
    '57P03',
    '53300',
  };

  /// What the clients say of a connection that is gone, both of them: neither
  /// has a type or a code for it.
  static const List<String> _lost = [
    'The underlying socket to Postgres has been closed unexpectedly',
    'Socket error: ',
    'Connection is closing down',
    'Unable to send message: the connection is closing or already closed',
    'Unable to send message: the connection to the server was closed ',
    'Attempting to execute query, but connection is not open',
    'Could not initialize SSL connection, connection closed during handshake',
    'The connection was closed: a read that shared it was not answered in time',
    pgNoAnswer,
    pgNotSentAgain,
  ];

  @override
  bool isUnreachable(Object error) => switch (error) {
    // Whatever ended the connection, nobody may be invited to try again.
    UnknownCommitException() => false,
    pg.ServerException(:final code) => unreachableCodes.contains(code),
    pg.PgException(:final message) => _lost.any(message.startsWith),
    // The login that did not end within the connect timeout.
    TimeoutException(:final message) => message == pgConnectTimeout,
    _ => UnreachableErrors.ofSocket(error, wasReached: _pool != null),
  };

  /// What a client says before it sends a statement: its connection had been
  /// closed by then. Or before it sends one again that has not run.
  static const List<String> _notSent = [
    'Connection is closing down',
    'Unable to send message: ',
    'Attempting to execute query, but connection is not open',
    pgNotSentAgain,
  ];

  /// Every one of [unreachableCodes]: the server rolls the statement back
  /// before it says so.
  @override
  bool hasEnded(Object error) => error is pg.ServerException;

  @override
  bool mayStillRun(Object error) => switch (error) {
    pg.ServerException() || UnknownCommitException() => false,
    TimeoutException(:final message) =>
      message == pgNotCancelled ||
          message == pgNotAsked ||
          // Of `Future.timeout`, by which `package:postgres` gives up.
          (message?.startsWith('Future not completed') ?? false),
    pg.PgException(:final message) => message.startsWith(
      'Query cancellation failed',
    ),
    _ => false,
  };

  /// Whether [error] is a data exception (SQLSTATE class 22): a value the
  /// server could not read as its column's type (`'abc'` for a uuid, a
  /// date or a boolean, a number out of range).
  static bool isDataException(Object error) =>
      error is pg.ServerException && (error.code?.startsWith('22') ?? false);

  /// The SQLSTATE codes of class 22 that the text of a bound value raises
  /// when PostgreSQL reads it as the type of the column it is compared with
  /// (PostgreSQL manual, appendix A): `22P02` invalid_text_representation
  /// (a word for a number, a uuid or a boolean), `22007`
  /// invalid_datetime_format, `22008` datetime_field_overflow, `22009`
  /// invalid_time_zone_displacement_value and `22015`
  /// interval_field_overflow (a text that is no date, time or interval, or
  /// one out of range), `22003` numeric_value_out_of_range (a number too
  /// large for the column), `22021` character_not_in_repertoire and `22P05`
  /// untranslatable_character (a text the database's encoding does not
  /// hold), and `22023` invalid_parameter_value (a date or a time whose
  /// text names a time zone the server does not know).
  ///
  /// The other codes of the class are errors of a query's own expressions
  /// (`22012` division_by_zero, the SQL/JSON, array and substring codes)
  /// or of writing a row, and are not here. An expression of the query can
  /// raise `22003`, `22P02` and `22023` on a row too (an addition out of
  /// range, a cast of a column's text, a function given an argument it
  /// does not take: `22023` is the code of many functions for that); the
  /// code does not tell the two apart.
  static const Set<String> refusedValueCodes = {
    '22P02',
    '22007',
    '22008',
    '22009',
    '22015',
    '22003',
    '22021',
    '22P05',
    '22023',
  };

  /// Whether [error] is PostgreSQL refusing the text of a bound value as
  /// its column's type ([refusedValueCodes]).
  static bool isRefusedValue(Object error) =>
      error is pg.ServerException && refusedValueCodes.contains(error.code);

  /// The SQLSTATE of [error], or null when it is not an error of the
  /// server or carries none.
  static String? errorCode(Object error) =>
      error is pg.ServerException ? error.code : null;

  Future<void> _configure(PgConnection connection) async {
    if (searchPath.isNotEmpty) {
      await connection.execute(searchPathStatement(searchPath), const []);
    }
    final idle = idleTransactionTimeout;
    if (idle != null) {
      await connection.execute(idleTransactionStatement(idle), const []);
    }
    await _identify(connection);
    if (connection.keepsStatements) {
      await _planEachTime(connection);
    }
  }

  /// Has the server plan a statement that is kept for the values at hand, as
  /// it does one that is not. By itself it goes over to a plan for any value
  /// after five runs; with a value that is rare in the table that plan can
  /// take a hundred times as long. A role or a database with a setting of its
  /// own keeps it. PostgreSQL before 12 has no such setting. A write that one
  /// plan serves for any values gets it all the same ([pgPlanAsUsual]).
  Future<void> _planEachTime(PgConnection connection) async {
    try {
      final set = await connection.execute(
        "SELECT set_config('plan_cache_mode', 'force_custom_plan', false) "
        "WHERE current_setting('plan_cache_mode', true) = 'auto'",
        const [],
      );
      if (set == 1) {
        connection.plansEachTime();
      }
    } on pg.ServerException catch (error) {
      if (error.severity != pg.Severity.error ||
          !connection.isOpen ||
          !connection.isIdle) {
        rethrow;
      }
      // Not PostgreSQL itself: keep no statement there.
      connection.backendIs(-1);
    }
  }

  /// The sessions of the open connections: `<pid>:<backend start>:<name>`,
  /// the backend pid, its start (seconds since the epoch, as text) and its
  /// tagged `application_name` ([applicationName]). A session the server
  /// refuses to tag or to show is left out: nothing proves it is this
  /// driver's, so it is never ended.
  @override
  List<String> sessionIds() => [
    for (final entry in _backends.entries)
      if (entry.key.isOpen) entry.value,
  ];

  /// Ends the session [id] ([sessionIds]) in one statement, only while the
  /// backend with its pid is the one that started then and carries its
  /// name: a pid the server gave again after that session ended ends
  /// nothing, unless it is given in the instant between the statement's
  /// read of the backend and its signal, which carries the pid alone (a
  /// race PostgreSQL itself leaves open). A backend that started then but carries another name now
  /// serves another client, as behind a pooler such as PgBouncer: nothing
  /// is ended, and [SessionReassignedException] says so.
  ///
  /// Behind a pooler in transaction or statement mode the check and the
  /// end are one statement, but the backend can change hands between the
  /// worker's report and that statement, and a backend that kept its name
  /// would be ended under another client: set
  /// `DB_TERMINATE_ORPHANED_SESSIONS=false` there.
  /// Runs before each statement [terminateSession] sends after its first,
  /// in tests: a statement after the one that found the backend
  /// reassigned could stall past the supervisor's wait, and the
  /// reassignment would then never be told.
  @visibleForTesting
  static Future<void> Function()? debugBeforeFurtherStatement;

  @override
  Future<bool> terminateSession(String id, {bool Function()? proceed}) async {
    final parts = id.split(':');
    final pid = int.tryParse(parts.first);
    if (pid == null || parts.length < 3) {
      return false;
    }
    final name = parts.skip(2).join(':');
    // One statement: the check, the end and whether the backend changed
    // hands, so the reassignment is told without another statement that
    // could stall past the supervisor's wait.
    const sql =
        r'SELECT application_name = $3 AS ours, '
        r'CASE WHEN application_name = $3 THEN pg_terminate_backend(pid) '
        r'ELSE false END AS ended FROM pg_stat_activity WHERE pid = $1::int '
        r'AND extract(epoch from backend_start)::text = $2';
    // Runs on another connection of the pool, acquired first, so that a
    // caller that gave up while it waited ends nothing.
    final outcome = await _acquiring(
      () => _session.withConnection((connection) async {
        if (proceed != null && !proceed()) {
          return (ended: false, reassigned: false);
        }
        final executor = _PgExecutor(connection, queryTimeout, connection);
        var sent = 0;
        // Each statement of the ending; nothing awaited before the first.
        Future<List<Map<String, Object?>>> run(
          String sql,
          List<Object?> bindings,
        ) async {
          if (sent++ > 0) {
            await debugBeforeFurtherStatement?.call();
          }
          return executor.select(sql, bindings);
        }

        final rows = await run(sql, [pid, parts[1], name]);
        if (rows.isEmpty) {
          return (ended: false, reassigned: false);
        }
        if (rows.first['ours'] != true) {
          return (ended: false, reassigned: true);
        }
        return (ended: rows.first['ended'] == true, reassigned: false);
      }),
      sql: sql,
    );
    if (outcome.reassigned) {
      // Without either name: this is logged, and the other one belongs to
      // another application.
      throw SessionReassignedException(
        'backend $pid now carries another application_name',
      );
    }
    return outcome.ended;
  }

  /// The [connect] under way, for all that ask for it meanwhile.
  SharedResult<void>? _connecting;

  @override
  Future<void> connect() async {
    if (_pool != null) {
      return;
    }
    final connecting = _connecting ??= SharedResult(_connect);
    try {
      await connecting.value;
    } finally {
      if (identical(_connecting, connecting)) {
        _connecting = null;
      }
    }
  }

  Future<void> _connect() async {
    final settings = PgSettings(
      endpoint: _endpoint,
      sslMode: _pgSslMode,
      securityContext: securityContext,
      connectTimeout: connectTimeout,
      queryTimeout: queryTimeout,
      applicationName: applicationName,
      maxConnections: maxConnections,
      keptStatements: statementCacheSize,
      sharedReads: sharedReads,
      requireAuth: requireAuth,
      onOpen: _configure,
    );
    final pool = switch (client) {
      .daravel => PgWirePool(settings, _serverIsFull),
      .package => PackagePool(settings, dateText),
    };
    _opening = pool;
    // Fail fast on bad credentials/hosts instead of at the first query.
    try {
      await _acquiring(
        () => _traced(
          () => pool.withConnection((c) => c.execute('SELECT 1', const [])),
        ),
      );
      if (!identical(_opening, pool)) {
        // close() came while it connected: package:postgres cannot end a
        // connect under way, so the pool is closed now it has arrived.
        throw StateError(
          'PostgreSQL connection [$name]: Connection closed during connect().',
        );
      }
    } catch (error, stack) {
      // A probe that fails after the connection opened (a query timeout on
      // an overloaded server) would leave a live backend in a pool nothing
      // references, and the manager connects again on the next query.
      await pool.close(force: true);
      if (!_caAlone) {
        rethrow;
      }
      Error.throwWithStackTrace(_explained(error), stack);
    } finally {
      if (identical(_opening, pool)) _opening = null;
    }
    _pool = pool;
  }

  /// How long [close] lets connections in use finish before closing them
  /// under their queries.
  static const Duration closeTimeout = Duration(seconds: 5);

  @override
  Future<void> close() async {
    // A connect() under way runs on (up to connectTimeout), then closes its
    // pool and fails with "Connection closed".
    _opening = null;
    _connecting = null;
    final pool = _pool;
    _pool = null;
    if (pool == null) {
      return;
    }
    try {
      // Waits for the connections in use: an abandoned transaction would
      // hold the shutdown for ever.
      await pool.close().timeout(closeTimeout);
    } on TimeoutException {
      await pool.close(force: true);
    }
  }

  pg.Endpoint get _endpoint => pg.Endpoint(
    host: unixSocketPath ?? host,
    isUnixSocket: unixSocketPath != null,
    port: port,
    database: database,
    username: username,
    password: password,
  );

  @override
  Stream<String> listen(String channel) {
    pg.Connection? connection;
    StreamSubscription<String>? subscription;
    var cancelled = false;
    late final StreamController<String> out;
    out = StreamController<String>(
      onListen: () async {
        try {
          final opened = connection = await pg.Connection.open(
            _endpoint,
            settings: pg.ConnectionSettings(
              sslMode: _pgSslMode,
              securityContext: securityContext,
              connectTimeout: connectTimeout,
              applicationName: applicationName,
              transformer: _loginPolicy?.guard,
            ),
          );
          if (cancelled) {
            // The listener left during the handshake (a client that
            // disconnected at once): onCancel found nothing to close, and
            // this dedicated backend would have lived until process exit.
            connection = null;
            await opened.close(force: true);
            return;
          }
          // Listed with the pool's, so that a killed worker's LISTEN
          // session is ended too.
          final session = PackageConnection(opened, dateText);
          await _identify(session);
          unawaited(
            session.closed.whenComplete(() {
              if (!out.isClosed) {
                unawaited(out.close());
              }
            }),
          );
          subscription = opened.channels[channel].listen(
            out.add,
            onError: out.addError,
            onDone: out.close,
          );
        } catch (error, stackTrace) {
          out.addError(error, stackTrace);
          // Closed here, not by the onCancel that the end of the stream
          // brings: a paused listener has that only once it resumes.
          final opened = connection;
          connection = null;
          await opened?.close(force: true);
          await out.close();
        }
      },
      onCancel: () async {
        cancelled = true;
        await subscription?.cancel();
        await connection?.close();
      },
    );
    return out.stream;
  }

  /// PostgreSQL's advisory lock of a transaction
  /// (`pg_try_advisory_xact_lock`) that stays open on a connection of its
  /// own until the lock is released.
  ///
  /// Not the lock of a session (`pg_advisory_lock`): behind PgBouncer in
  /// transaction mode that one is taken on whatever server connection the
  /// statement got, stays on it after it went back to the pooler, and is
  /// released on another. A transaction keeps its server connection until it
  /// ends, in every mode that has transactions, so its lock is held as long
  /// as it should be and never longer.
  ///
  /// The transaction is idle and `READ COMMITTED`, so it holds no snapshot:
  /// it does not hold back vacuum, and a `CREATE INDEX CONCURRENTLY` does
  /// not wait for it.
  ///
  /// The lock is one per schema, the one unqualified tables are created in
  /// (`current_schema()` with this connection's [searchPath]): applications
  /// and tenants that share a database, each with a `migrations` table of
  /// its own, do not wait for each other.
  @override
  Future<AdvisoryLock?> advisoryLock(
    String name, {
    required Duration wait,
    void Function()? onWait,
  }) async {
    AdvisoryLock.checkedName(name);
    final connection = await pg.Connection.open(
      _endpoint,
      settings: pg.ConnectionSettings(
        sslMode: _pgSslMode,
        securityContext: securityContext,
        connectTimeout: connectTimeout,
        queryTimeout: queryTimeout,
        applicationName: applicationName,
        transformer: _loginPolicy?.guard,
      ),
    );
    // The simple protocol: no prepared statement for a pooler to lose.
    Future<pg.Result> run(String sql) =>
        connection.execute(sql, queryMode: pg.QueryMode.simple);
    var inSchema = '';
    try {
      final taken = await AdvisoryLock.poll(
        () async {
          // Bounded: a pooler without a connection to give may answer
          // after minutes, or never. Not by [connectTimeout], which may be
          // off.
          await run('BEGIN ISOLATION LEVEL READ COMMITTED READ ONLY')
              .timeout(wait + const Duration(seconds: 10));
          // The server's limits on a transaction that is long (since 17) or
          // idle, for this one: it is both by design. The second is not off
          // but longer than the keep-alive, for a host that vanished.
          await run(
            "SELECT set_config(name, CASE name WHEN 'transaction_timeout' "
            "THEN '0' ELSE '${AdvisoryLock.silenceLimit.inMilliseconds}' END, "
            "true) FROM pg_settings WHERE name IN ('transaction_timeout', "
            "'idle_in_transaction_session_timeout')",
          );
          if (searchPath.isNotEmpty) {
            // Undone by the ROLLBACK that ends the transaction.
            await run(searchPathStatement(searchPath));
          }
          final schema = await run(
            "SELECT coalesce(current_schema(), '')::text AS schema",
          );
          inSchema = '${schema.first.first}';
          final key = advisoryKey(name, inSchema);
          final rows = await run(
            'SELECT pg_try_advisory_xact_lock($key)::int AS taken',
          );
          if ('${rows.first.first}' == '1') {
            return true;
          }
          await run('ROLLBACK');
          return false;
        },
        wait: wait,
        onWait: onWait,
      );
      if (!taken) {
        await connection.close();
        return null;
      }
    } catch (_) {
      await connection.close(force: true);
      rethrow;
    }
    return AdvisoryLock(
      check: () async {
        await run('SELECT 1');
        return true;
      },
      // Of the transaction, so it ends with it, after the commit. Asked for,
      // not waited for: see [AdvisoryLock.poll]. One at REPEATABLE READ takes
      // its snapshot with this question: a commit between the two, some
      // microseconds, it does not see.
      join: (tx) async {
        final key = advisoryKey('$name:work', inSchema);
        final rows = await tx.select(
          'SELECT pg_try_advisory_xact_lock($key)::int AS taken',
        );
        return rows.single['taken'] == 1;
      },
      release: () async {
        try {
          await run('ROLLBACK');
        } finally {
          await connection.close();
        }
      },
    );
  }

  /// The key of the advisory lock [name] of [schema]: the first 56 bits of
  /// a SHA-1 over both. PostgreSQL keeps the keys of each database apart.
  static int advisoryKey(String name, String schema) => sha1
      .convert(utf8.encode('daravel:$name:$schema'))
      .bytes
      .take(7)
      .fold(0, (key, byte) => key << 8 | byte);

  PgPool get _session {
    final pool = _pool;
    if (pool == null) {
      throw StateError(
        'PostgreSQL connection [$name] is not open; call connect() first.',
      );
    }
    return pool;
  }

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const [],
  ]) => _measured(
    sql,
    bindings,
    (s, values, timeout, work) =>
        s.select(sql, values, timeout: timeout, work: work),
    isRead: true,
  );

  @internal
  @override
  Future<List<Map<String, Object?>>> selectColumns(
    String sql,
    List<Object?> bindings,
  ) => _measured(
    sql,
    bindings,
    (s, values, timeout, work) =>
        s.selectColumns(sql, values, timeout: timeout, work: work),
    isRead: true,
  );

  @override
  Future<int> execute(String sql, [List<Object?> bindings = const []]) =>
      _measured(
        sql,
        bindings,
        (s, values, timeout, work) =>
            s.execute(sql, values, timeout: timeout, work: work),
      );

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const [],
  ]) => _measured(
    sql,
    bindings,
    (s, values, timeout, work) =>
        s.value(sql, values, timeout: timeout, work: work),
  );

  /// Runs [sql] with the simple query protocol, several statements
  /// included (`DB.unprepared`); `select`, `execute` and `insertGetId` use
  /// the extended protocol, where PostgreSQL refuses a second statement.
  @override
  Future<void> unprepared(String sql) => _measured(
    sql,
    const <Object?>[],
    (s, _, timeout, work) => s.script(sql, timeout: timeout, work: work),
    isScript: true,
  );

  /// [date] as PostgreSQL's text output for the type [oid] (what PDO gives
  /// Laravel): `2024-01-01`, `2024-01-01 10:00:00.5`, `...+00` for a
  /// `timestamptz`, which the driver reads in UTC; `0044-03-15 BC` before the
  /// year 1.
  @visibleForTesting
  static String dateText(DateTime date, int oid) {
    final utc = date.toUtc();
    final year = utc.year;
    final isDate = oid == PgOid.date;
    final isZoned = oid == PgOid.timestamptz;
    final micros = utc.millisecond * 1000 + utc.microsecond;
    if (year < 1 || year > 9999) {
      // A year of five or six digits, or one before the year 1: PostgreSQL has
      // no year 0, which is 1 BC.
      final era = year < 1 ? ' BC' : '';
      String two(int value) => value.toString().padLeft(2, '0');
      final day =
          '${(year < 1 ? 1 - year : year).toString().padLeft(4, '0')}-'
          '${two(utc.month)}-${two(utc.day)}';
      if (isDate) {
        return '$day$era';
      }
      final fraction = micros == 0
          ? ''
          : '.${micros.toString().padLeft(6, '0').replaceFirst(RegExp(r'0+$'), '')}';
      return '$day ${two(utc.hour)}:${two(utc.minute)}:${two(utc.second)}'
          '$fraction${isZoned ? '+00' : ''}$era';
    }
    // The usual four-digit year: digits written into a template, as
    // [jsonDate] does.
    final out = _dateTextUnits;
    _putDigits(out, 0, 4, year);
    _putDigits(out, 5, 2, utc.month);
    _putDigits(out, 8, 2, utc.day);
    if (isDate) {
      return String.fromCharCodes(out, 0, 10);
    }
    _putDigits(out, 11, 2, utc.hour);
    _putDigits(out, 14, 2, utc.minute);
    _putDigits(out, 17, 2, utc.second);
    var end = 19;
    if (micros != 0) {
      out[19] = 0x2E; // .
      _putDigits(out, 20, 6, micros);
      end = 26;
      while (out[end - 1] == 0x30) {
        end--;
      }
    }
    if (isZoned) {
      out[end++] = 0x2B; // +
      out[end++] = 0x30;
      out[end++] = 0x30;
    }
    return String.fromCharCodes(out, 0, end);
  }

  /// [run], with the pool's wait for a connection reported as a
  /// [PoolExhaustedException] rather than an anonymous `TimeoutException`
  /// that reads like a slow query.
  Future<T> _acquiring<T>(
    Future<T> Function() run, {
    String sql = '',
    List<Object?> bindings = const [],
  }) async {
    try {
      return await run();
    } on Exception catch (error, stack) {
      if (_exhausted(error, sql, bindings) case final exhausted?) {
        Error.throwWithStackTrace(exhausted, stack);
      }
      rethrow;
    }
  }

  /// What [error] is reported as when it says that the pool gave none.
  PoolExhaustedException? _exhausted(
    Exception error,
    String sql,
    List<Object?> bindings,
  ) => switch (error) {
    TimeoutException(message: pgPoolTimeout) => PoolExhaustedException(
      name,
      connectTimeout,
      sql: sql,
      bindings: bindings,
    ),
    pg.ServerException() when hasNoConnectionLeft(error) =>
      PoolExhaustedException.refused(name, error, sql: sql, bindings: bindings),
    _ => null,
  };

  /// When the pool last said that the server has no connection left.
  Stopwatch? _saidFull;

  /// The server refused the pool another connection, which goes on with the
  /// [connections] it has: said once a minute.
  void _serverIsFull(int connections, Object refusal) {
    if (_saidFull case final said? when said.elapsed.inSeconds < 60) {
      return;
    }
    _saidFull = Stopwatch()..start();
    _warn(
      fullServerWarning(
        name,
        refusal,
        connections: connections,
        wanted: maxConnections,
      ),
    );
  }

  /// Tells [queryWaited] of a query that is done, and may be saved: what goes
  /// wrong there is no error of the query.
  void _tellWaited(int waited) {
    try {
      queryWaited?.call(Duration(microseconds: waited));
    } catch (error) {
      _warn('A listener of the pool waits failed: ${diagnosisLine(error)}');
    }
  }

  /// [run], one statement, on a connection of the pool. It asks for the
  /// connection itself, for a listener or the handler limit may want the
  /// wait, and a [CancellationToken] may end the work during it.
  Future<T> _measured<T>(
    String sql,
    List<Object?> bindings,
    _Query<T> run, {
    bool isScript = false,
    bool isRead = false,
  }) {
    final ending = _ending;
    _ending = null;
    final pool = _pool;
    if (pool is! PgWirePool) {
      return _measuredLong(sql, bindings, run, isScript: isScript);
    }
    // Others may join a read that shares, also on a connection that was free.
    final shares = isRead && sharedReads > 1 && pool.mayShare(sql);
    final asked = pgNow();
    if (!shares) {
      if (pool.takeReady(asked) case final connection?) {
        return _onReady(
          pool,
          connection,
          asked,
          sql,
          bindings,
          run,
          isScript ? null : queryTimeout,
          ending,
        );
      }
    }
    return _measuredLong(
      sql,
      bindings,
      run,
      isScript: isScript,
      shares: shares,
      askedAt: asked,
    );
  }

  /// [run] on [connection], which was free at [since] ([pgNow]): with one
  /// future, for this is most queries of an application that has connections
  /// enough. An error takes a longer way ([_failedOn]).
  Future<T> _onReady<T>(
    PgWirePool pool,
    PgWireConnection connection,
    int since,
    String sql,
    List<Object?> bindings,
    _Query<T> run,
    Duration? limit,
    QueryEnding<Object?>? ending,
  ) {
    void Function({required bool connected})? ended;
    _inFlight++;
    _lent++;
    final Future<T> running;
    try {
      ended = ConnectionWaits.current?.begin(pool, maxConnections);
      _waitedFor(0, PoolWaitProbe.current, poolWaits);
      ended?.call(connected: true);
      TransactionLevel.throwIfGivenUp();
      running = _limited(
        (timeout, work) => run(connection, bindings, timeout, work),
        limit,
      );
    } catch (error, stack) {
      return Future<T>.sync(
        () => _failedOn(
          pool,
          connection,
          since,
          ended,
          sql,
          bindings,
          error,
          stack,
          null,
        ),
      );
    }
    final last = ending is QueryEnding<T> ? ending : null;
    last?.isTaken = true;
    // Leads a trace taken in a callback on to who awaits the query.
    @pragma('vm:awaiter-link')
    late final Future<T> told;
    return told = running.then(
      (result) {
        try {
          _checkIdle(connection);
        } catch (error, stack) {
          return _andThen(
            _failedOn<T>(
              pool,
              connection,
              since,
              ended,
              sql,
              bindings,
              error,
              stack,
              told,
            ),
            last,
          );
        }
        _lent--;
        final retiring = pool.giveBack(connection, since, null);
        if (retiring != null) {
          return _andThen(_resultAfter(retiring, result), last);
        }
        _inFlight--;
        _tellWaited(0);
        return last == null ? result : last.value(result);
      },
      onError: (Object error, StackTrace stack) => _andThen(
        _failedOn<T>(
          pool,
          connection,
          since,
          ended,
          sql,
          bindings,
          error,
          stack,
          told,
        ),
        last,
      ),
    );
  }

  /// [answer], and what comes behind it.
  static Future<T> _andThen<T>(Future<T> answer, QueryEnding<T>? last) =>
      last == null ? answer : answer.then(last.value, onError: last.error);

  Future<T> _resultAfter<T>(Future<void> retiring, T result) async {
    try {
      await retiring;
    } finally {
      _inFlight--;
    }
    _tellWaited(0);
    return result;
  }

  /// Gives [connection] back, and then fails with [cause], or with what
  /// [_neverSent] makes of it, and the trace of the code that ran [sql]: at
  /// once, unless the connection has to be reset or closed. [told] is the
  /// future of that code: the closure that calls this has to hold it, for the
  /// trace.
  Future<T> _failedOn<T>(
    PgWirePool pool,
    PgWireConnection connection,
    int since,
    void Function({required bool connected})? ended,
    String sql,
    List<Object?> bindings,
    Object cause,
    StackTrace stack,
    Future<Object?>? told,
  ) {
    _lent--;
    final failure = cause is Exception ? cause : null;
    final retiring = pool.giveBack(connection, since, failure);
    final error = _neverSent(cause, sql, bindings) ?? cause;
    if (retiring != null) {
      return _failedAfter(retiring, ended, error, stack);
    }
    _inFlight--;
    ended?.call(connected: false);
    // Not thrown: a callback that throws the error it was given keeps the
    // trace it came with. A future that has failed already is taken over as it
    // is, without a turn in between.
    final failed = Completer<T>.sync();
    failed.future.ignore();
    failed.completeError(error, failure == null ? stack : _withCaller(stack));
    return failed.future;
  }

  Future<T> _failedAfter<T>(
    Future<void> retiring,
    void Function({required bool connected})? ended,
    Object error,
    StackTrace stack,
  ) async {
    try {
      await retiring;
    } finally {
      _inFlight--;
      ended?.call(connected: false);
    }
    Error.throwWithStackTrace(
      error,
      error is Exception ? _withCaller(stack) : stack,
    );
  }

  Future<T> _measuredLong<T>(
    String sql,
    List<Object?> bindings,
    _Query<T> run, {
    required bool isScript,
    bool shares = false,
    int? askedAt,
  }) async {
    final pool = _session;
    final limit = isScript ? null : queryTimeout;
    final probe = PoolWaitProbe.current;
    final poolWait = poolWaits;
    final ended = ConnectionWaits.current?.begin(pool, maxConnections);
    final asked = askedAt ?? pgNow();
    // Whether [sql] may be with the server, and may write.
    var isLent = false;
    int? waited;
    _inFlight++;
    try {
      if (pool is! PgWirePool) {
        // It asks for the connection first, and sends the values after that.
        final values = pgOwned(bindings);
        int? wait;
        final result = await _acquiring(
          () => pool.withConnection((connection) async {
            isLent = true;
            ended?.call(connected: true);
            try {
              wait = pgNow() - asked;
              _connected(wait!, probe, poolWait);
              TransactionLevel.throwIfGivenUp();
              final result = await _traced(
                () => _limited(
                  (timeout, work) => run(connection, values, timeout, work),
                  limit,
                ),
              );
              _checkIdle(connection);
              return result;
            } finally {
              _lent--;
            }
          }),
          sql: sql,
          bindings: bindings,
        );
        waited = wait;
        return result;
      }
      if (shares) {
        int? wait;
        final result = await _shared(pool, sql, bindings, run, asked, (time) {
          wait = time;
          _waitedFor(time, probe, poolWait);
          ended?.call(connected: true);
        });
        waited = wait;
        return result;
      }
      // The same without a future for every step: this is each query of an
      // application.
      final ready = pool.takeReady(asked);
      // Its caller may do anything with the list while it waits.
      final values = ready != null ? bindings : PgWriter.frozen(bindings);
      final PgWireConnection connection;
      try {
        connection = ready ?? await pool.acquire();
      } on Exception catch (error, stack) {
        // As [_acquiring], without its future: under load most queries wait.
        if (_exhausted(error, sql, bindings) case final exhausted?) {
          Error.throwWithStackTrace(exhausted, stack);
        }
        rethrow;
      }
      isLent = true;
      final since = ready != null ? asked : pgNow();
      Object? failure;
      try {
        _connected(since - asked, probe, poolWait);
        ended?.call(connected: true);
        TransactionLevel.throwIfGivenUp();
        final result = await _limited(
          (timeout, work) => run(connection, values, timeout, work),
          limit,
        );
        _checkIdle(connection);
        waited = since - asked;
        return result;
      } on Exception catch (error, stack) {
        failure = error;
        Error.throwWithStackTrace(error, _withCaller(stack));
      } finally {
        _lent--;
        final retiring = pool.giveBack(connection, since, failure);
        if (retiring != null) {
          await retiring;
        }
      }
    } on Exception catch (error, stack) {
      final unreachable = isLent
          ? _neverSent(error, sql, bindings)
          : _unreachable(error, sql, bindings);
      if (unreachable == null) {
        rethrow;
      }
      Error.throwWithStackTrace(unreachable, stack);
    } finally {
      _inFlight--;
      ended?.call(connected: false);
      if (waited != null) {
        _tellWaited(waited);
      }
    }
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

  /// Whether a client says with [error] that it found its connection closed
  /// when it was to send the statement.
  static bool _isBeforeSending(Exception error) =>
      error is pg.PgException &&
      error is! pg.ServerException &&
      _notSent.any(error.message.startsWith);

  /// [run], one short read, on a connection that others may use meanwhile
  /// (`DB_PGSQL_SHARED_READS`). It asked at [asked] ([pgNow]); [connected] is
  /// told once how many microseconds it waited for the connection.
  Future<T> _shared<T>(
    PgWirePool pool,
    String sql,
    List<Object?> bindings,
    _Query<T> run,
    int asked,
    void Function(int waited) connected,
  ) async {
    // It may wait, and be sent more than once.
    final values = PgWriter.frozen(bindings);
    int? began;
    Object? lastWord;
    while (true) {
      final ready = pool.takeLine(began == null ? asked : pgNow());
      final line =
          ready ??
          await _acquiring<PgLine>(
            began == null
                ? pool.waitForLine
                : _lineWithin(pool, _leftOf(began, pgNow())),
            sql: sql,
            bindings: bindings,
          );
      _sharing++;
      try {
        final now = ready != null && began == null ? asked : pgNow();
        if (began == null) {
          connected(now - asked);
        }
        // Never sent, it tries as often as it takes, in the one time it has.
        final left = began == null ? null : _leftOf(began, now);
        final since = began ??= now;
        final connection = line.connection;
        if (!connection.takesReads && (left == null || left > Duration.zero)) {
          continue;
        }
        try {
          return await _limited(
            left == null
                ? (timeout, work) => run(connection, values, timeout, work)
                : _inTime(connection, run, values, now, left),
            queryTimeout,
          );
        } on PgNotRun catch (error) {
          if (error.isStopped) {
            // It had this connection, and has it for as long as it takes.
            return await _onceMore(connection, run, values, since, error);
          }
          rethrow;
        }
      } on PgNotRun catch (error) {
        if (error.wasSent) {
          lastWord = error.cause;
        }
      } on Exception catch (error, stack) {
        Error.throwWithStackTrace(error, _withCaller(stack));
      } finally {
        _sharing--;
        pool.leave(line);
      }
      if (lastWord != null) {
        return _sendAgain(pool, run, values, began!, lastWord);
      }
    }
  }

  /// [run], a read that was [stopped] for those behind it on [connection]: once
  /// more, there, in what is left of the time it has had since [began].
  Future<T> _onceMore<T>(
    PgWireConnection connection,
    _Query<T> run,
    List<Object?> values,
    int began,
    PgNotRun stopped,
  ) async {
    // The same cancel can hit it once more, and then not again. When others
    // were sent on this connection and never passed on, each of them can.
    final most = max(3, 1 + connection.cancelsUnderWay);
    for (var runs = 2; runs <= most; runs++) {
      try {
        return await connection.again(began + queryTimeout.inMicroseconds, () {
          TransactionLevel.throwIfGivenUp();
          final now = pgNow();
          _sentAgain++;
          return _limited(
            _inTime(connection, run, values, now, _leftOf(began, now)),
            queryTimeout,
          );
        });
      } on PgNotRun catch (error) {
        if (!error.isStopped) {
          rethrow;
        }
        stopped = error;
      }
    }
    throw stopped.cause;
  }

  /// [run], a read whose connection the server ended with [cause] before it
  /// came to it: once more, on a connection of its own, in what is left of the
  /// time it has had since [began]. Without time, [cause] is its error.
  Future<T> _sendAgain<T>(
    PgWirePool pool,
    _Query<T> run,
    List<Object?> values,
    int began,
    Object cause,
  ) async {
    final PgWireConnection connection;
    try {
      connection = await _within(
        pool.acquire(),
        _leftOf(began, pgNow()),
        (late) => pool.giveBack(late, pgNow(), null)?.ignore(),
      );
    } on TimeoutException {
      Error.throwWithStackTrace(cause, _withCaller(StackTrace.current));
    }
    _lent++;
    final since = pgNow();
    Object? failure;
    try {
      final left = _leftOf(began, since);
      if (left <= Duration.zero) {
        throw cause;
      }
      TransactionLevel.throwIfGivenUp();
      _sentAgain++;
      final result = await _limited(
        _inTime(connection, run, values, since, left),
        queryTimeout,
      );
      _checkIdle(connection);
      return result;
    } on Exception catch (error, stack) {
      failure = identical(error, cause) ? null : error;
      Error.throwWithStackTrace(error, _withCaller(stack));
    } finally {
      _lent--;
      final retiring = pool.giveBack(connection, since, failure);
      if (retiring != null) {
        await retiring;
      }
    }
  }

  /// A line for a read that has [left] of its time, however long the pool may
  /// be waited for.
  static Future<PgLine> Function() _lineWithin(
    PgWirePool pool,
    Duration left,
  ) =>
      () => _within(pool.waitForLine(), left, pool.leave);

  /// What [asking] gives, or a [TimeoutException] once [left] is over. What it
  /// still gets then goes to [giveBack].
  static Future<T> _within<T>(
    Future<T> asking,
    Duration left,
    void Function(T late) giveBack,
  ) async {
    try {
      return await asking.timeout(
        left,
        onTimeout: () => throw TimeoutException(
          'Query timed out while waiting for the connection to become '
          'available.',
        ),
      );
    } on TimeoutException {
      asking.then<void>(giveBack, onError: (_) {}).ignore();
      rethrow;
    }
  }

  /// What a query that began at [began] has left of [queryTimeout] at [now].
  Duration _leftOf(int began, int now) =>
      queryTimeout - Duration(microseconds: now - began);

  /// [run] on [connection] for a read that has [left] of its time at [now].
  /// Its work may leave it less, and that may change, but never more.
  static _Statement<T> _inTime<T>(
    PgWireConnection connection,
    _Query<T> run,
    List<Object?> values,
    int now,
    Duration left,
  ) =>
      (timeout, work) => connection.until(
        now + left.inMicroseconds,
        () => run(
          connection,
          values,
          timeout != null && timeout < left ? timeout : left,
          work,
        ),
      );

  /// As the pool's own `execute` does: a statement that leaves a transaction
  /// open is an error, not something to drop quietly (the pool then closes
  /// the connection, rolling it back).
  static void _checkIdle(PgConnection connection) {
    if (connection.isOpen && !connection.isIdle) {
      throw pg.PgException(_leftOpen);
    }
  }

  /// The error of a statement that leaves a transaction open, word for word
  /// the pool's own (`Pool.execute`).
  static const String _leftOpen =
      'The statement left a transaction open on a pooled connection, '
      'which was closed and rolled back. Use `runTx` or `withConnection` '
      'for multi-statement transactions.';

  /// A query or a transaction got its connection after [waited] microseconds.
  void _connected(
    int waited,
    PoolWaitProbe? probe,
    void Function(Duration waited)? poolWait,
  ) {
    _lent++;
    _waitedFor(waited, probe, poolWait);
  }

  static void _waitedFor(
    int waited,
    PoolWaitProbe? probe,
    void Function(Duration waited)? poolWait,
  ) {
    if (probe != null || poolWait != null) {
      final time = Duration(microseconds: waited);
      probe?.waited = time;
      poolWait?.call(time);
    }
  }

  /// Runs [body] in a transaction on a pooled connection.
  ///
  /// The pool closes the connection behind any error that is not a
  /// `PgException`, and the body's errors never are: queries arrive
  /// wrapped in [QueryException], timeouts and application errors are the
  /// application's own. `runTx` has rolled back by then, so the connection
  /// is clean; the error is carried out of the pool as a value instead and
  /// rethrown here, and only a connection the error broke (a fatal server
  /// error, a lost socket, a failed `ROLLBACK`) is still discarded.
  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) async {
    final pool = _session;
    final probe = PoolWaitProbe.current;
    final poolWait = poolWaits;
    final asked = pgNow();
    final ended = ConnectionWaits.current?.begin(pool, maxConnections);
    final token = CancellationToken.current;
    _inFlight++;
    final outcome =
        await _acquiring(
          () => _traced(
            () => pool.withConnection((connection) async {
              ended?.call(connected: true);
              try {
                _connected(pgNow() - asked, probe, poolWait);
                token?.throwIfCancelled();
                return _TxOutcome<T>.value(
                  await connection.transaction<T>(
                    (session) =>
                        body(_PgExecutor(session, queryTimeout, connection)),
                  ),
                );
              } on pg.PgException {
                // The pool's own judgement: it keeps the connection unless the
                // error broke it.
                rethrow;
              } catch (error, stack) {
                // A connection the error did break (a fatal server error behind a
                // QueryException, a failed ROLLBACK) is closed by now, and the
                // pool discards closed connections whatever the outcome.
                return _TxOutcome<T>.error(error, stack);
              } finally {
                _lent--;
              }
            }),
          ),
        ).whenComplete(() {
          _inFlight--;
          ended?.call(connected: false);
        });
    return outcome.unwrap();
  }
}

/// One statement on a session, with the values it was called with.
typedef _Query<T> = Future<T> Function(
  PgSession session,
  List<Object?> values,
  Duration? timeout,
  CancellationToken? work,
);

/// One statement, with its `timeout` and `work` as [PgSession] has them.
typedef _Statement<T> = Future<T> Function(
  Duration? timeout,
  CancellationToken? work,
);

/// Calls [run] with the limit of the next statement when the work it belongs
/// to has less time left than [queryTimeout]; null keeps that one. The client
/// cancels the statement on the server (CancelRequest) once it passes, and
/// gives the connection to the next one only when that is done.
///
/// `package:postgres` does not hold a script to a query timeout, so there all
/// the time left is given to it: [queryTimeout] is null then. Throws when the
/// work was given up.
Future<T> _limited<T>(_Statement<T> run, Duration? queryTimeout) {
  final work = CancellationToken.current?..throwIfCancelled();
  final left = work?.remaining;
  return left == null || queryTimeout != null && left >= queryTimeout
      ? run(null, null)
      : run(left, work);
}

/// Runs [run] and, when it fails, adds the trace of the code awaiting it to
/// the error's, which begins at the socket. package:postgres adds one too,
/// but takes it before every statement; it is told not to
/// (`ignoreStackTraces`), and a statement that succeeds costs no trace.
Future<T> _traced<T>(Future<T> Function() run) async {
  try {
    return await run();
  } on Exception catch (error, stack) {
    Error.throwWithStackTrace(error, _withCaller(stack));
  }
}

/// [stack], which begins at the socket, with that of the code awaiting it.
Chain _withCaller(StackTrace stack) =>
    Chain([Trace.from(stack), Trace.current(1)]);

/// What a transaction body ended with, carried out of the pool's
/// `withConnection` so that an error does not cost the connection.
final class _TxOutcome<T> {
  _TxOutcome.value(T this._value) : _error = null, _stack = null;
  _TxOutcome.error(Object this._error, StackTrace this._stack) : _value = null;

  final T? _value;
  final Object? _error;
  final StackTrace? _stack;

  T unwrap() {
    final error = _error;
    if (error != null) {
      Error.throwWithStackTrace(error, _stack!);
    }
    return _value as T;
  }
}

final class _PgExecutor
    implements
        ColumnSelect,
        UnpreparedExecutor,
        SavepointExecutor,
        OpenTransaction,
        SeenEnds {
  _PgExecutor(this._session, this._queryTimeout, this._connection);

  final PgSession _session;
  final Duration _queryTimeout;
  final PgConnection _connection;

  @override
  bool get isStillOpen => !_connection.mayHaveSaved;

  @override
  bool get hasEnded => _connection.hasEndedTransaction;

  @override
  BodyEnds get ends => _connection.ends;

  // Each answer of PostgreSQL tells it, also an error.
  @override
  Future<void>? settleEnds() => null;

  Future<T> _run<T>(_Statement<T> run, {bool isScript = false}) =>
      _traced(() => _limited(run, isScript ? null : _queryTimeout));

  @override
  SqlDialect get dialect => SqlDialect.postgres;

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const [],
  ]) => _run(
    (timeout, work) =>
        _session.select(sql, bindings, timeout: timeout, work: work),
  );

  @override
  Future<List<Map<String, Object?>>> selectColumns(
    String sql,
    List<Object?> bindings,
  ) => _run(
    (timeout, work) =>
        _session.selectColumns(sql, bindings, timeout: timeout, work: work),
  );

  @override
  Future<void> unprepared(String sql) =>
      // `package:postgres` does not hold a simple query to [_queryTimeout], so
      // all the time left is given to it.
      _run(
        (timeout, work) => _session.script(sql, timeout: timeout, work: work),
        isScript: true,
      );

  @override
  Future<int> execute(String sql, [List<Object?> bindings = const []]) => _run(
    (timeout, work) =>
        _session.execute(sql, bindings, timeout: timeout, work: work),
  );

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const [],
  ]) => _run(
    (timeout, work) =>
        _session.value(sql, bindings, timeout: timeout, work: work),
  );

  @override
  Future<void> savepoint(String name) => switch (_session) {
    final PgSavepoints session => _traced(() => session.savepoint(name)),
    _ => execute('SAVEPOINT $name'),
  };

  @override
  Future<void> releaseSavepoint(String name) => switch (_session) {
    final PgSavepoints session => _traced(() => session.release(name)),
    _ => execute('RELEASE SAVEPOINT $name'),
  };

  @override
  Future<void> rollbackToSavepoint(String name) => switch (_session) {
    final PgSavepoints session => _traced(
      () => session.rollbackTo(name, isDone: true),
    ),
    _ => execute('ROLLBACK TO SAVEPOINT $name'),
  };
}

/// `0000-00-00 00:00:00` and room for a fraction and `+00`.
final Uint8List _dateTextUnits = Uint8List(29)
  ..setAll(0, '0000-00-00 00:00:00'.codeUnits);

/// Writes [value] as [width] decimal digits into [out] at [at].
void _putDigits(Uint8List out, int at, int width, int value) {
  for (var i = at + width - 1; i >= at; i--) {
    out[i] = 0x30 + value % 10;
    value ~/= 10;
  }
}
