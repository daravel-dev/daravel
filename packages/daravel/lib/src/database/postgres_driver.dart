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
import '../foundation/clock.dart';
import '../foundation/container.dart';
import '../foundation/exceptions.dart';
import 'advisory_lock.dart';
import 'column_rows.dart';
import 'connection_waits.dart';
import 'database_config.dart';
import 'postgres_infinity.dart';
import 'query_executor.dart';
import 'statement_cache.dart';

/// SSL modes exposed without leaking the `postgres` package type.
enum PostgresSslMode {
  /// No TLS (`DB_SSLMODE=disable`), for a local or private network.
  disable,

  /// TLS without checking the certificate (`require`).
  require,

  /// TLS with the certificate and host name checked (`verify-full`).
  verifyFull,
}

/// PostgreSQL driver backed by `package:postgres` (pure Dart, pooled).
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
        ColumnSelect,
        UnpreparedExecutor {
  /// SQLSTATE 23505 (`unique_violation`), as Laravel checks it.
  @override
  bool isUniqueConstraintError(Object error) =>
      error is pg.ServerException && error.code == '23505';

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
  });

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

  /// Connections lent out and queries waiting; null without [poolWaits]
  /// (the pool's own `execute` shows neither) or while not connected. The
  /// pool does not say how many connections it holds open, so `idle` is
  /// null.
  @override
  PoolUsage? poolUsage() => poolWaits == null || _pool == null
      ? null
      : PoolUsage(inUse: _lent, waiting: _inFlight - _lent);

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
  ///   `verify-ca` is as strict as `verify-full`, with a [warning].
  /// - `prefer`, `allow`: no TLS, as before, with a [warning] that names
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
  final Map<pg.Connection, String> _backends = <pg.Connection, String>{};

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
  Future<void> _identify(pg.Connection connection) async {
    try {
      await _tagAndRead(connection);
    } on pg.ServerException catch (error) {
      if (error.severity != pg.Severity.error ||
          !connection.isOpen ||
          connection.transactionStatus != pg.TransactionStatus.idle) {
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

  Future<void> _tagAndRead(pg.Connection connection) async {
    final tagged = _names[connection] ??= _taggedName();
    await connection.execute(
      pg.Sql(r"SELECT set_config('application_name', $1, false)"),
      parameters: [tagged],
    );
    await debugAfterNaming?.call((sql) => connection.execute(sql).then((_) {}));
    final row = (await connection.execute(
      'SELECT pid, extract(epoch from backend_start)::text, application_name '
      'FROM pg_stat_activity WHERE pid = pg_backend_pid()',
    )).firstOrNull;
    if (row == null || row.length < 3 || row[2] != tagged) {
      // A server that does not show its own backend (a compatible server,
      // a proxy), or a backend read back under another name than the tag
      // just set (a transaction pooler handed the read to another
      // backend): the session is not known, and so never ended.
      _backends.remove(connection);
      return;
    }
    final known = _backends.containsKey(connection);
    _backends[connection] = '${row[0]}:${row[1]}:${row[2]}';
    if (!known) {
      unawaited(
        connection.closed.whenComplete(() => _backends.remove(connection)),
      );
    }
  }

  @override
  final String name;

  pg.Pool<Object?>? _pool;

  /// The pool [connect] is opening; [close] lets it go, and [connect]
  /// closes it when it arrives.
  pg.Pool<Object?>? _opening;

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

  Future<void> _configure(pg.Connection connection) async {
    if (searchPath.isNotEmpty) {
      await connection.execute(searchPathStatement(searchPath));
    }
    final idle = idleTransactionTimeout;
    if (idle != null) {
      await connection.execute(idleTransactionStatement(idle));
    }
    await _identify(connection);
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
        final executor = _PgExecutor(connection, queryTimeout, _columns);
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

  @override
  Future<void> connect() async {
    if (_pool != null) {
      return;
    }
    final pool = pg.Pool<Object?>.withEndpoints(
      [_endpoint],
      settings: pg.PoolSettings(
        maxConnectionCount: maxConnections,
        sslMode: _pgSslMode,
        securityContext: securityContext,
        connectTimeout: connectTimeout,
        queryTimeout: queryTimeout,
        applicationName: applicationName,
        // Taken by [_traced] when a statement fails, not on every one.
        ignoreStackTraces: true,
        typeRegistry: postgresTypes,
        onOpen: _configure,
      ),
    );
    _opening = pool;
    // Fail fast on bad credentials/hosts instead of at the first query.
    try {
      await _traced(() => pool.execute(pg.Sql('SELECT 1')));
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
          await _identify(opened);
          unawaited(
            opened.closed.whenComplete(() {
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

  pg.Pool<Object?> get _session {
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
  ]) => _measured(sql, bindings, (e) => e.select(sql, bindings));

  /// The columns of the statements run last.
  final StatementCache<_PgColumns> _columns = StatementCache();

  @internal
  @override
  Future<List<Map<String, Object?>>> selectColumns(
    String sql,
    List<Object?> bindings,
  ) => _measured(sql, bindings, (e) => e.selectColumns(sql, bindings));

  @override
  Future<int> execute(String sql, [List<Object?> bindings = const []]) =>
      _measured(sql, bindings, (e) => e.execute(sql, bindings));

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const [],
  ]) => _measured(sql, bindings, (e) => e.insertGetId(sql, bindings));

  /// Runs [sql] with the simple query protocol, several statements
  /// included (`DB.unprepared`); `select`, `execute` and `insertGetId` use
  /// the extended protocol, where PostgreSQL refuses a second statement.
  @override
  Future<void> unprepared(String sql) =>
      _measured(sql, const <Object?>[], (e) => e.unprepared(sql));

  /// [date] as PostgreSQL's text output for the type [oid] (what PDO gives
  /// Laravel): `2024-01-01`, `2024-01-01 10:00:00.5`, `...+00` for a
  /// `timestamptz`, which the driver reads in UTC; `0044-03-15 BC` before the
  /// year 1.
  @visibleForTesting
  static String dateText(DateTime date, int oid) {
    final utc = date.toUtc();
    final year = utc.year;
    final isDate = oid == _PgExecutor._date;
    final isZoned = oid == _PgExecutor._timestamptz;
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

  /// What `package:postgres` says when no connection became free within
  /// [connectTimeout].
  static const String _poolTimeout = 'Failed to acquire pool lock.';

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
    } on TimeoutException catch (error, stack) {
      if (error.message != _poolTimeout) {
        rethrow;
      }
      Error.throwWithStackTrace(
        PoolExhaustedException(
          name,
          connectTimeout,
          sql: sql,
          bindings: bindings,
        ),
        stack,
      );
    }
  }

  /// Asks for the connection itself when a listener or the handler limit
  /// wants the wait, or a [CancellationToken] may end the work during it;
  /// the pool's own `execute` hides it.
  Future<T> _measured<T>(
    String sql,
    List<Object?> bindings,
    Future<T> Function(_PgExecutor executor) run,
  ) {
    final pool = _session;
    final probe = PoolWaitProbe.current;
    final waits = ConnectionWaits.current;
    final poolWait = poolWaits;
    final token = CancellationToken.current;
    if (probe == null && waits == null && poolWait == null && token == null) {
      return _acquiring(
        () => run(_PgExecutor(pool, queryTimeout, _columns)),
        sql: sql,
        bindings: bindings,
      );
    }
    final ended = waits?.begin(pool, maxConnections);
    final watch = Stopwatch()..start();
    _inFlight++;
    return _acquiring(
      () => pool.withConnection((connection) async {
        ended?.call(connected: true);
        try {
          _connected(watch.elapsed, probe, poolWait);
          // Work given up while it waited runs nothing: see [_PgExecutor].
          final result = await run(
            _PgExecutor(connection, queryTimeout, _columns),
          );
          // As the pool's own `execute` does: a statement that leaves a
          // transaction open is an error, not something to drop quietly
          // (`withConnection` then closes the connection, rolling it back).
          if (connection.transactionStatus != pg.TransactionStatus.idle) {
            throw pg.PgException(_leftOpen);
          }
          return result;
        } finally {
          _lent--;
        }
      }),
      sql: sql,
      bindings: bindings,
    ).whenComplete(() {
      _inFlight--;
      ended?.call(connected: false);
    });
  }

  /// The error of a statement that leaves a transaction open, word for word
  /// the pool's own (`Pool.execute`).
  static const String _leftOpen =
      'The statement left a transaction open on a pooled connection, '
      'which was closed and rolled back. Use `runTx` or `withConnection` '
      'for multi-statement transactions.';

  /// A query or a transaction got its connection after [waited].
  void _connected(
    Duration waited,
    PoolWaitProbe? probe,
    void Function(Duration waited)? poolWait,
  ) {
    _lent++;
    probe?.waited = waited;
    poolWait?.call(waited);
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
    final watch = probe == null && poolWait == null
        ? null
        : (Stopwatch()..start());
    final ended = ConnectionWaits.current?.begin(pool, maxConnections);
    final token = CancellationToken.current;
    _inFlight++;
    final outcome =
        await _acquiring(
          () => _traced(
            () => pool.withConnection((connection) async {
              ended?.call(connected: true);
              try {
                _connected(watch?.elapsed ?? Duration.zero, probe, poolWait);
                token?.throwIfCancelled();
                return _TxOutcome<T>.value(
                  await connection.runTx<T>(
                    (session) =>
                        body(_PgExecutor(session, queryTimeout, _columns)),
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

/// Runs [run] and, when it fails, adds the trace of the code awaiting it to
/// the error's, which begins at the socket. package:postgres adds one too,
/// but takes it before every statement; it is told not to
/// (`ignoreStackTraces`), and a statement that succeeds costs no trace.
Future<T> _traced<T>(Future<T> Function() run) async {
  try {
    return await run();
  } on Exception catch (error, stack) {
    Error.throwWithStackTrace(
      error,
      Chain([Trace.from(stack), Trace.current()]),
    );
  }
}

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

/// The columns of a statement's result as `package:postgres` gives them, and
/// what follows from them.
final class _PgColumns {
  _PgColumns(List<pg.ResultSchemaColumn> columns)
    : names = [
        for (final (i, column) in columns.indexed) column.columnName ?? '[$i]',
      ],
      types = [for (final column in columns) column.typeOid];

  final List<String> names;
  final List<int> types;

  /// The type of each column that is read further ([_PgExecutor._textTypes]),
  /// 0 for the others; null when there is none.
  late final List<int>? texts = types.any(_PgExecutor._textTypes.contains)
      ? [
          for (final type in types)
            _PgExecutor._textTypes.contains(type) ? type : 0,
        ]
      : null;

  /// The names, or null when two of them are the same.
  late final ColumnTable? table = names.toSet().length == names.length
      ? ColumnTable(names)
      : null;

  /// Whether a result with [columns] has these.
  bool fits(List<pg.ResultSchemaColumn> columns) {
    if (columns.length != names.length) {
      return false;
    }
    for (var i = 0; i < columns.length; i++) {
      final column = columns[i];
      if (column.typeOid != types[i] ||
          (column.columnName ?? '[$i]') != names[i]) {
        return false;
      }
    }
    return true;
  }
}

final class _PgExecutor implements ColumnSelect, UnpreparedExecutor {
  _PgExecutor(this._session, this._queryTimeout, this._columns);

  final pg.Session _session;
  final Duration _queryTimeout;
  final StatementCache<_PgColumns> _columns;

  /// The limit of the next statement when the work it belongs to has less
  /// time left than [_queryTimeout]; null keeps that one. The package
  /// cancels the statement on the server (CancelRequest) once it passes,
  /// and gives the connection to the next one only when that is done.
  Duration? get _limit {
    final left = _left;
    return left == null || left >= _queryTimeout ? null : left;
  }

  /// The time the work of the next statement has left; null for no limit.
  /// Throws when that work was given up.
  static Duration? get _left {
    final token = CancellationToken.current;
    token?.throwIfCancelled();
    return token?.remaining;
  }

  @override
  SqlDialect get dialect => SqlDialect.postgres;

  Future<pg.Result> _execute(
    Object sql, {
    Object? parameters,
    pg.QueryMode? queryMode,
    bool ignoreRows = false,
    Duration? timeout,
  }) => _traced(
    () => _session.execute(
      sql,
      parameters: parameters,
      queryMode: queryMode,
      ignoreRows: ignoreRows,
      timeout: timeout,
    ),
  );

  static List<Object?> _normalize(List<Object?> bindings) => [
    for (final value in bindings)
      switch (value) {
        // As text: package:postgres puts quotes around a single date, which a
        // date type reads past and a text column kept.
        DateTime() => dateParameter(value),
        Enum() => value.name,
        // A typed float8 goes out in binary, where Infinity and NaN are plain
        // values; untyped, package:postgres sends them as text.
        double() when !value.isFinite => pg.TypedValue(pg.Type.double, value),
        // Only a Uint8List means bytes. Untyped, package:postgres sends it as
        // `\x...` text, which is a bytea only where the server infers one
        // from a column; typed, it goes out as a bytea everywhere. A plain
        // List<int> stays an array, for int[] columns and `= ANY(?)`.
        Uint8List() => pg.TypedValue(pg.Type.byteArray, value),
        List<Object?>() => _utcDates(value) ?? value,
        _ => value,
      },
  ];

  /// A list of dates as an array of what each would be alone, in UTC; null
  /// when [list] is another one, or goes out like that by itself.
  ///
  /// `package:postgres` writes a local [DateTime] in a list with its wall
  /// clock and offset, and a `timestamp` or `date` ignores the offset. It
  /// refuses a list of another class, such as the [DatabaseDateTime]s of rows,
  /// and one of several, such as `[date, 'infinity']` read from an array.
  static List<Object?>? _utcDates(List<Object?> list) {
    if (list is List<String?> || list is List<num?>) {
      return null;
    }
    var dates = false;
    var plain = true;
    var texts = false;
    for (final item in list) {
      switch (item) {
        case null:
          break;
        case DateTime():
          dates = true;
          plain &= item.isUtc && item.runtimeType == DateTime;
        case final String text when isOutsideDateTime(text):
          texts = true;
        default:
          return null;
      }
    }
    if (!dates || plain && !texts) {
      return null;
    }
    return [
      for (final item in list)
        if (item is! DateTime)
          item
        else if (texts)
          dateParameter(item)
        else
          DateTime.fromMicrosecondsSinceEpoch(
            item.microsecondsSinceEpoch,
            isUtc: true,
          ),
    ];
  }

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const [],
  ]) async {
    final result = await _execute(
      pg.Sql(sql),
      parameters: _normalize(bindings),
      timeout: _limit,
    );
    return _maps(result);
  }

  @override
  Future<List<Map<String, Object?>>> selectColumns(
    String sql,
    List<Object?> bindings,
  ) async {
    final result = await _execute(
      pg.Sql(sql),
      parameters: _normalize(bindings),
      timeout: _limit,
    );
    final schema = result.schema.columns;
    var columns = _columns[sql];
    if (columns == null || !columns.fits(schema)) {
      _columns[sql] = columns = _PgColumns(schema);
    }
    final table = columns.table;
    // For duplicate labels keep normal map semantics: last value wins.
    if (table == null) {
      return _maps(result);
    }
    final texts = columns.texts;
    return ColumnRows.of(table, [for (final row in result) _cells(row, texts)]);
  }

  /// The values of [row] as [select] gives them; [texts] is
  /// [_PgColumns.texts].
  static List<Object?> _cells(pg.ResultRow row, List<int>? texts) {
    final cells = List<Object?>.of(row, growable: false);
    if (texts != null) {
      for (var i = 0; i < cells.length; i++) {
        final type = texts[i];
        if (type != 0) {
          cells[i] = _readText(cells[i], type);
        }
      }
    }
    return cells;
  }

  static List<Map<String, Object?>> _maps(pg.Result result) {
    final text = <String, int>{
      for (final column in result.schema.columns)
        if (_textTypes.contains(column.typeOid))
          column.columnName ?? '': column.typeOid,
    };
    // `ResultRow.toColumnMap` for the first row; a later one starts as a
    // copy of it, in one block, and every value is written over, so no
    // hash table grows (#750).
    final names = [
      for (final (i, column) in result.schema.columns.indexed)
        column.columnName ?? '[$i]',
    ];
    Map<String, Object?>? first;
    final rows = <Map<String, Object?>>[];
    for (final row in result) {
      final map = first == null
          ? <String, Object?>{}
          : Map<String, Object?>.of(first);
      for (var i = 0; i < names.length; i++) {
        map[names[i]] = row[i];
      }
      _readTexts(map, text);
      first ??= map;
      rows.add(map);
    }
    return rows;
  }

  // pg_type: date, timestamp, timestamptz.
  static const int _date = 1082;
  static const int _timestamp = 1114;
  static const int _timestamptz = 1184;
  // pg_type: cidr, inet, macaddr. package:postgres leaves them undecoded.
  static const int _cidr = 650;
  static const int _inet = 869;
  static const int _macaddr = 829;
  static const int _macaddr8 = 774;
  static const Set<int> _textTypes = {
    _date,
    _timestamp,
    _timestamptz,
    _cidr,
    _inet,
    _macaddr,
    _macaddr8,
  };

  static void _readTexts(Map<String, Object?> map, Map<String, int> columns) {
    for (final MapEntry(:key, :value) in columns.entries) {
      map[key] = _readText(map[key], value);
    }
  }

  /// [value] of the type [oid], one of [_textTypes], as the application gets
  /// it.
  static Object? _readText(Object? value, int oid) => switch (value) {
    final DateTime date => DatabaseDateTime(
      date,
      PostgresDriver.dateText(date, oid),
    ),
    // A network type. A date that is no DateTime is a text already
    // ([postgresTypes]).
    final pg.UndecodedBytes raw =>
      raw.isBinary ? networkText(raw.bytes, oid) : raw.asString,
    _ => value,
  };

  /// A binary `inet`, `cidr` or `macaddr[8]` value as PostgreSQL prints it:
  /// `10.0.0.1`, `2001:db8::1/64`, `10.0.0.0/8`, `08:00:2b:01:02:03`.
  static String networkText(List<int> bytes, int oid) {
    if (oid == _macaddr || oid == _macaddr8) {
      return [for (final byte in bytes) byte.toRadixString(16).padLeft(2, '0')]
          .join(':');
    }
    // family, netmask bits, is_cidr, address length, address.
    final raw = Uint8List.fromList(bytes.sublist(4));
    final bits = bytes[1];
    final address = InternetAddress.fromRawAddress(raw).address;
    return oid == _cidr || bits != raw.length * 8 ? '$address/$bits' : address;
  }

  @override
  Future<void> unprepared(String sql) async {
    // A String, not pg.Sql: no placeholder parsing, sent as it is. The
    // package does not hold a simple query to [_queryTimeout], so all the
    // time left is given to it.
    await _execute(
      sql,
      queryMode: pg.QueryMode.simple,
      ignoreRows: true,
      timeout: _left,
    );
  }

  @override
  Future<int> execute(String sql, [List<Object?> bindings = const []]) async {
    final result = await _execute(
      pg.Sql(sql),
      parameters: _normalize(bindings),
      timeout: _limit,
    );
    return result.affectedRows;
  }

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const [],
  ]) async {
    final result = await _execute(
      pg.Sql(sql),
      parameters: _normalize(bindings),
      timeout: _limit,
    );
    if (result.isEmpty || result.first.isEmpty) {
      return null;
    }
    return result.first.first;
  }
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
