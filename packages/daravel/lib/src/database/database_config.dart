import 'dart:convert' show utf8;
import 'dart:io' show File, FileSystemException, Platform;

import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../foundation/config.dart';
import '../foundation/config_validator.dart';
import '../foundation/env.dart';
import '../foundation/exceptions.dart';
import '../foundation/url_redaction.dart' as redact_url;
import 'postgres_driver.dart';
import 'rsa_public_key.dart';

/// A single named connection (`config/database.php` parity).
final class ConnectionConfig {
  /// One connection's settings, read from `DB_*` or `DB_URL` in `.env`.
  const ConnectionConfig({
    required this.driver,
    required this.database,
    this.host,
    this.port,
    this.username,
    this.password,
    this.options = const <String, Object?>{},
  });

  /// This connection with what [url] gives, merged as Laravel 12's
  /// `ConfigurationUrlParser` does for `DB_URL`: the scheme sets the driver
  /// (`postgres`/`postgresql` → `pgsql`, `mysql2` → `mysql`, `sqlite3` →
  /// `sqlite`), the host, port, user, password and database it contains
  /// replace this connection's, and its query string adds options. Parts
  /// the URL leaves out keep their values: as in Laravel, a URL that names
  /// a user but no password (`pgsql://app@db/shop`) keeps the configured
  /// password (`DB_PASSWORD`), and `app:@` sets an empty one. A malformed
  /// URL throws a [FormatException] that quotes it only through
  /// [redactUrl].
  ///
  /// A URL that turns a PostgreSQL connection into MySQL or MariaDB, or
  /// back, throws a [ConfigException]: this connection's TLS and key
  /// settings were read for its own driver (PostgreSQL's `sslmode` default
  /// is `disable`, and the MySQL server key pin is MySQL's), so the URL is
  /// applied to the connection of the driver it names, as
  /// [DatabaseConfig.fromEnv] does with `DB_URL`. MySQL and MariaDB share
  /// their settings, and a SQLite connection holds none of a server's, so
  /// those merge as Laravel does.
  ConnectionConfig withUrl(String url, {String basePath = '.', int? pool}) {
    if (url.startsWith('sqlite:') || url.startsWith('sqlite3:')) {
      final file = ConnectionConfig.fromUrl(
        'sqlite:${url.substring(url.indexOf(':') + 1)}',
        basePath: basePath,
      );
      return ConnectionConfig(
        driver: 'sqlite',
        database: file.database,
        options: options,
      );
    }
    final uri = _parse(url);
    final driver = driverOfUrl(url) ?? this.driver;
    final from = _serverFamily(this.driver);
    final to = _serverFamily(driver);
    if (from != null && to != null && from != to) {
      throw ConfigException(
        'DB_URL names the $driver driver for a ${this.driver} connection, '
        'whose TLS and key settings are ${this.driver}\'s: apply it to the '
        '$driver connection (as DatabaseConfig.fromEnv does), so the '
        'settings of $driver come with it.',
      );
    }
    final user = uri.userInfo.isEmpty ? null : uri.userInfo.split(':');
    final database = uri.path.length > 1 ? uri.path.substring(1) : null;
    return ConnectionConfig(
      driver: driver,
      database: database == null ? this.database : _decode(database, url),
      host: uri.host.isEmpty ? host : uri.host,
      port: uri.hasPort ? uri.port : port,
      username: user == null ? username : _decode(user.first, url),
      password: user == null || user.length < 2
          ? password
          : _decode(user.sublist(1).join(':'), url),
      options: <String, Object?>{
        // A connection that was SQLite (the default one, `sqlite`) has no
        // pool: DB_POOL_SIZE is the one of the server the URL names.
        if (pool != null &&
            DatabaseConfig.pooledDrivers.contains(driver) &&
            !options.containsKey('pool'))
          'pool': pool,
        ...options,
        for (final MapEntry(:key, :value) in uri.queryParameters.entries)
          // Kept as text for a driver with a pool when it is not a
          // number, to be refused rather than read as none (`pool=null`).
          key: key == 'pool' && DatabaseConfig.pooledDrivers.contains(driver)
              ? int.tryParse(value) ?? value
              // The security settings as written, never blank: `null` or an
              // empty value must not turn the env's setting back to its
              // default (a key path `00123` is a file name; retrieval is
              // read by publicKeyRetrievalOption, which refuses `0x1`).
              : _securityOptions.contains(key) &&
                    // A client certificate is PostgreSQL's only: MySQL
                    // and MariaDB do not read one, so there it is
                    // ignored as fromUrl ignores it.
                    ((key != 'sslcert' && key != 'sslkey') ||
                        _serverFamily(driver) == 'pgsql')
              ? _urlSecurityOption(key, value)
              : _native(value),
      },
    );
  }

  /// The Unix socket this connection goes to in place of a host and port, for
  /// a server on the same machine: the `unix_socket` (`DB_SOCKET`) of MySQL
  /// and MariaDB, or a path as [host] with PostgreSQL. Null over TCP.
  String? get unixSocket => switch (_serverFamily(driver)) {
    'mysql' => switch ('${options['unix_socket'] ?? ''}'.trim()) {
      '' => null,
      final path => path,
    },
    'pgsql' when host?.startsWith('/') ?? false => host,
    _ => null,
  };

  /// Whether a query made for [other] reads the same tables when it runs on
  /// this connection: the server and the database are the same, and in
  /// PostgreSQL the `search_path`. For one whose tables are all [qualified]
  /// less is enough, for what stands before the dot is the database in MySQL
  /// and MariaDB, and the schema in PostgreSQL.
  ///
  /// It compares settings: one server by two names (a socket and a port, two
  /// host names) counts as two. A connection without a `search_path` counts
  /// as one with `public`, whatever the server has as its default, and
  /// `"$user"` is passed over, for few users have a schema of their name.
  @internal
  bool readsTablesOf(ConnectionConfig other, {bool qualified = false}) {
    final family = _serverFamily(driver);
    if (family != _serverFamily(other.driver) || _server != other._server) {
      return false;
    }
    return switch (family) {
      'mysql' => qualified || database == other.database,
      'pgsql' =>
        database == other.database &&
            (qualified || _searchPath == other._searchPath),
      _ =>
        driver == other.driver &&
            database != ':memory:' &&
            (database == other.database ||
                driver == 'sqlite' && p.equals(database, other.database)),
    };
  }

  String get _server => switch (unixSocket) {
    final socket? when _serverFamily(driver) == 'mysql' => socket,
    _ =>
      '${switch (host?.toLowerCase()) {
        null || '' || '127.0.0.1' || '::1' => 'localhost',
        final name => name,
      }}:${port ?? (_serverFamily(driver) == 'pgsql' ? 5432 : 3306)}',
  };

  String get _searchPath {
    final schemas = PostgresDriver.parseSearchPath(options['search_path'])
        .where((schema) => schema != r'$user');
    return schemas.isEmpty ? 'public' : schemas.join(',');
  }

  /// The settings family of a server [driver]: `pgsql`, or `mysql` for
  /// MySQL and MariaDB; null for SQLite and other drivers.
  static String? _serverFamily(String driver) => switch (driver) {
    _ when DatabaseConfig.postgresDrivers.contains(driver) => 'pgsql',
    'mysql' || 'mariadb' => 'mysql',
    _ => null,
  };

  /// The options of `DB_URL` that decide what is trusted: TLS, its CA,
  /// the client certificate and its key, and the MySQL server key and its
  /// retrieval.
  static const Set<String> _securityOptions = {
    'sslmode',
    'sslrootcert',
    'require_auth',
    'sslcert',
    'sslkey',
    'server_public_key',
    'public_key_retrieval',
  };

  /// The `sslmode` names a driver reads (any case, `_` for `-`): libpq's
  /// and MySQL's `--ssl-mode`. A URL's mode must be one of them: the MySQL
  /// driver reads another `DB_SSLMODE` as `require` with a warning, which
  /// from a URL would turn the env's `verify-full` into unchecked TLS.
  static const Set<String> _sslModes = {
    'disable',
    'disabled',
    'allow',
    'prefer',
    'preferred',
    'require',
    'required',
    'verify-ca',
    'verify-full',
    'verifyfull',
    'verify-identity',
  };

  /// A security option [key] of `DB_URL` ([_securityOptions]), as
  /// written; a blank one is a [ConfigException], since it would read as
  /// unset and turn the env's setting (`DB_SSLMODE=verify-full`, a pinned
  /// key, retrieval off) back to its default. The URL is not quoted: it
  /// may hold a password.
  static String _urlSecurityOption(String key, String value) {
    if (value.trim().isEmpty) {
      throw ConfigException(
        '$key in DB_URL is empty: give a value, or leave it out to keep '
        'the setting of the environment.',
      );
    }
    if (key == 'sslmode' &&
        !_sslModes.contains(value.trim().toLowerCase().replaceAll('_', '-'))) {
      // The mode is quoted: it is not secret, and it names the mistake.
      throw ConfigException(
        'sslmode "$value" in DB_URL is not an SSL mode: use disable, '
        'require, verify-ca or verify-full (MySQL also reads disabled, '
        'preferred, required and verify-identity), or leave it out to keep '
        'the setting of the environment.',
      );
    }
    return value;
  }

  /// The driver [url]'s scheme names, as [withUrl] reads it (`postgres`
  /// and `postgresql` → `pgsql`, `mysql2` → `mysql`, `sqlite3` →
  /// `sqlite`); null when it names none or cannot be read.
  static String? driverOfUrl(String url) {
    if (url.startsWith('sqlite:') || url.startsWith('sqlite3:')) {
      return 'sqlite';
    }
    return switch (Uri.tryParse(url)?.scheme) {
      null || '' => null,
      'postgres' || 'postgresql' => 'pgsql',
      'mysql2' => 'mysql',
      final scheme => scheme,
    };
  }

  /// A query value as PHP's `parseStringsToNativeTypes` reads it.
  static Object? _native(String value) => switch (value) {
    'true' => true,
    'false' => false,
    'null' => null,
    _ => int.tryParse(value) ?? double.tryParse(value) ?? value,
  };

  /// [url] with its password and sensitive query values masked
  /// (`?password=`, `?sslpassword=`; see `redactUrl`), for messages: the
  /// error of a malformed `DB_URL` reaches `doctor`'s output, the boot
  /// log and error trackers, where `user:secret@` must not. It needs no
  /// valid URL.
  static String redactUrl(String url) => redact_url.redactUrl(url);

  /// [url] parsed, or a [FormatException] that displays a redacted URL.
  static Uri _parse(String url) {
    try {
      return Uri.parse(url);
    } on FormatException {
      throw FormatException('Malformed database URL: "${redactUrl(url)}".');
    }
  }

  /// [part] of [url] percent-decoded; a malformed escape names [url] only
  /// redacted, as [_parse] does.
  static String _decode(String part, String url) {
    try {
      return Uri.decodeComponent(part);
    } catch (_) {
      throw FormatException(
        'Malformed percent-encoding in database URL: "${redactUrl(url)}".',
      );
    }
  }

  /// A connection from a URL, as Laravel's `DB_URL`:
  /// `pgsql://user:secret@host:5432/app?sslmode=require&pool=5`,
  /// `mysql://user@host/app`, `mariadb://...`, `sqlite:database/app.sqlite`
  /// or `sqlite::memory:`. User and password are URL-decoded; a relative
  /// SQLite path resolves against [basePath].
  factory ConnectionConfig.fromUrl(String url, {String basePath = '.'}) {
    if (url.startsWith('sqlite:')) {
      var path = url.substring('sqlite:'.length);
      if (path.startsWith('//')) {
        path = path.substring(2); // sqlite:///abs/path is /abs/path
        if (Platform.isWindows && RegExp(r'^/[A-Za-z]:').hasMatch(path)) {
          path = path.substring(1); // and sqlite:///D:/path is D:/path
        }
      }
      if (path.isEmpty) {
        throw FormatException('No SQLite file in "${redactUrl(url)}".');
      }
      return ConnectionConfig(
        driver: 'sqlite',
        database: path == ':memory:' || p.isAbsolute(path)
            ? path
            : p.join(basePath, path),
      );
    }
    final uri = Uri.tryParse(url);
    final driver = switch (uri?.scheme) {
      'pgsql' || 'postgres' || 'postgresql' => 'pgsql',
      'mysql' => 'mysql',
      'mariadb' => 'mariadb',
      _ => null,
    };
    if (uri == null || driver == null) {
      throw FormatException(
        'Not a database URL: "${redactUrl(url)}" (pgsql://, mysql://, '
        'mariadb:// or sqlite:).',
      );
    }
    // Not `pathSegments`, which are decoded already.
    final database = uri.path.split('/').where((s) => s.isNotEmpty).join('/');
    if (database.isEmpty) {
      throw FormatException('No database name in "${redactUrl(url)}".');
    }
    final user = uri.userInfo.split(':');
    final query = uri.queryParameters;
    return ConnectionConfig(
      driver: driver,
      database: _decode(database, url),
      host: uri.host.isEmpty ? '127.0.0.1' : uri.host,
      port: uri.hasPort ? uri.port : (driver == 'pgsql' ? 5432 : 3306),
      username: user.first.isEmpty ? null : _decode(user.first, url),
      password: user.length > 1
          ? _decode(user.sublist(1).join(':'), url)
          : null,
      options: <String, Object?>{
        // Kept as text when it is not a number: the driver refuses it.
        'pool': query.containsKey('pool')
            ? int.tryParse(query['pool']!) ?? query['pool']
            : 10,
        // Absent stays null: with a CA and no mode, the drivers verify.
        'sslmode': switch (query['sslmode']) {
          null => null,
          final mode => _urlSecurityOption('sslmode', mode),
        },
        // The CA, and a client certificate with its key (PEM paths).
        'sslrootcert': ?switch (query['sslrootcert']) {
          null => null,
          final path => _urlSecurityOption('sslrootcert', path),
        },
        'statement_cache_size': ?switch (query['statement_cache_size']) {
          null => null,
          final text => int.tryParse(text) ?? text,
        },
        'shared_reads': ?query['shared_reads'],
        if (driver == 'pgsql') ...{
          'sslcert': ?switch (query['sslcert']) {
            null => null,
            final path => _urlSecurityOption('sslcert', path),
          },
          'sslkey': ?switch (query['sslkey']) {
            null => null,
            final path => _urlSecurityOption('sslkey', path),
          },
          'require_auth': ?switch (query['require_auth']) {
            null => null,
            final names => _urlSecurityOption('require_auth', names),
          },
        },
        if (driver != 'pgsql') ...{
          'unix_socket': ?query['unix_socket'],
          'charset': query['charset'] ?? 'utf8mb4',
          'collation': query['collation'] ?? 'utf8mb4_unicode_ci',
          'timezone': query['timezone'],
          'init_commands': ?query['init_commands'],
          'server_public_key': ?switch (query['server_public_key']) {
            null => null,
            final path => _urlSecurityOption('server_public_key', path),
          },
          'public_key_retrieval': ?switch (query['public_key_retrieval']) {
            null => null,
            final value => _urlSecurityOption('public_key_retrieval', value),
          },
        },
      },
    );
  }

  /// The driver: `sqlite`, `pgsql`, `mysql` or `mariadb`.
  final String driver;

  /// The database name, or the file path for SQLite.
  final String database;

  /// The server host; null for SQLite.
  final String? host;

  /// The server port; null for SQLite or the driver's default.
  final int? port;

  /// The user name.
  final String? username;

  /// The password.
  final String? password;

  /// Driver-specific options, such as `sslmode` or `charset`.
  final Map<String, Object?> options;

  /// The settings as a map, for `config:show` and driver factories; the
  /// password is included, so never log it.
  Map<String, Object?> toMap() => <String, Object?>{
    'driver': driver,
    'database': database,
    'host': host,
    'port': port,
    'username': username,
    'password': password == null ? null : '********',
    'options': options,
  };
}

/// Database configuration section.
final class DatabaseConfig implements ConfigSection {
  /// Boot check: `DB_CONNECTION` must name a configured connection, a
  /// PostgreSQL default connection a known `DB_SSLMODE` and a
  /// `DB_PGSQL_SHARED_READS` that does something, and a MySQL or MariaDB one a
  /// valid `DB_STATEMENT_CACHE_SIZE` ([statementCacheSizeOption]).
  static Iterable<ConfigIssue> check(Env env, ConfigRepository config) {
    if (!config.hasSection<DatabaseConfig>()) {
      return const [];
    }
    final db = config.section<DatabaseConfig>();
    final connection = db.connections[db.defaultConnection];
    // The drivers whose pool Daravel reads; another driver's factory reads
    // its own options its own way.
    if (connection != null && pooledDrivers.contains(connection.driver)) {
      try {
        poolSizeOption(
          connection.options['pool'],
          connection: db.defaultConnection,
        );
        _checkTimeouts(connection.options, db.defaultConnection);
      } on ConfigException catch (error) {
        return [ConfigIssue(ConfigIssueLevel.error, error.message)];
      }
    }
    if (connection == null) {
      return [
        ConfigIssue(
          ConfigIssueLevel.error,
          'DB_CONNECTION=${db.defaultConnection} is not a configured '
          'connection (available: ${db.connections.keys.join(', ')}).',
        ),
      ];
    }
    // Only the default connection: DB_SSLMODE also feeds the built-in
    // `pgsql` entry of an application on MySQL, whose names (`REQUIRED`)
    // PostgreSQL does not know. Other connections fail when opened.
    if (connection.driver == 'pgsql') {
      try {
        PostgresDriver.sslModeFor(connection);
        final sharedReads = PostgresDriver.sharedReadsOption(
          connection.options['shared_reads'],
        );
        final idle = switch (sharedReads) {
          0 => null,
          1 => 'one read on a connection is what 0 gives',
          _
              when PostgresDriver.clientOf(connection.options['client']) ==
                  PostgresClient.package =>
            'DB_PGSQL_CLIENT=package does not share connections',
          _ => null,
        };
        if (idle != null) {
          return [
            ConfigIssue(
              ConfigIssueLevel.warning,
              'DB_PGSQL_SHARED_READS=$sharedReads does nothing: $idle. Use 8 '
              'for many short reads at once, or 0.',
            ),
          ];
        }
      } on ConfigException catch (error) {
        return [ConfigIssue(ConfigIssueLevel.error, error.message)];
      }
    }
    if (connection.driver == 'mysql' || connection.driver == 'mariadb') {
      try {
        statementCacheSizeOption(
          connection.options['statement_cache_size'],
          connection: db.defaultConnection,
        );
        final sharedReads = mysqlSharedReadsOption(
          connection.options['shared_reads'],
          connection: db.defaultConnection,
        );
        serverPublicKeyOption(
          connection.options['server_public_key'],
          connection: db.defaultConnection,
        );
        publicKeyRetrievalOption(
          connection.options['public_key_retrieval'],
          connection: db.defaultConnection,
        );
        if (sharedReads == 1) {
          return const [
            ConfigIssue(
              ConfigIssueLevel.warning,
              'DB_MYSQL_SHARED_READS=1 does nothing: one read on a connection '
              'is what 0 gives. Use 8 for many short reads at once, or 0.',
            ),
          ];
        }
      } on ConfigException catch (error) {
        return [ConfigIssue(ConfigIssueLevel.error, error.message)];
      }
    }
    return const [];
  }

  /// The drivers pass over a timeout that they cannot read: it would be the
  /// default one, and for a transaction that is idle none.
  static void _checkTimeouts(Map<String, Object?> options, String connection) {
    const most = 0x7fffffffffffffff ~/ Duration.microsecondsPerSecond;
    for (final (option, setting) in const [
      ('connect_timeout', 'DB_CONNECT_TIMEOUT'),
      ('query_timeout', 'DB_QUERY_TIMEOUT'),
      ('idle_transaction_timeout', 'DB_IDLE_TRANSACTION_TIMEOUT'),
    ]) {
      final text = '${options[option] ?? ''}'.trim();
      final seconds = text.isEmpty ? 0 : int.tryParse(text);
      if (seconds == null || seconds > most) {
        throw ConfigException(
          '$setting ($option of connection [$connection]) must be a whole '
          'number of seconds, or 0 for none, got "$text".',
        );
      }
    }
  }

  /// The drivers that read the `pool` option ([poolSizeOption]).
  static const Set<String> pooledDrivers = {
    ...postgresDrivers,
    'mysql',
    'mariadb',
  };

  /// The driver names of PostgreSQL.
  static const Set<String> postgresDrivers = {
    'pgsql',
    'postgres',
    'postgresql',
  };

  /// The `pool` option of a PostgreSQL, MySQL or MariaDB connection
  /// (`DB_POOL_SIZE`, or `pool` in `DB_URL`): the connections its pool
  /// opens, a whole number of at least 1; null when it is not set, so the
  /// driver's default (10) applies. Anything else, 0 and text included, is
  /// a [ConfigException] naming [connection] and the value: [check] reports
  /// it at boot for the default connection, and the driver throws it when
  /// it is made for any other.
  static int? poolSizeOption(Object? value, {required String connection}) {
    if (value == null) {
      return null;
    }
    if (value is int && value >= 1) {
      return value;
    }
    throw ConfigException(
      'The pool of the $connection connection (DB_POOL_SIZE, or pool in '
      'DB_URL) must be a whole number of 1 or more, or DB_POOL_SIZE=auto; '
      'got "$value".',
    );
  }

  /// The `statement_cache_size` option of a MySQL or MariaDB connection
  /// (`DB_STATEMENT_CACHE_SIZE`): the prepared statements each pooled
  /// connection keeps, a whole number of at least 1, given as a number or
  /// its text. Null when it is not set (null, empty or blank), so the
  /// driver's default applies. Anything else, 0 and negative numbers
  /// included, is a [ConfigException] naming [connection] and the value:
  /// [check] reports it at boot for the default connection, and the driver
  /// throws it when it is made for any other.
  static int? statementCacheSizeOption(
    Object? value, {
    required String connection,
  }) {
    final size = switch (value) {
      null => null,
      final int number => number,
      final String text when text.trim().isEmpty => null,
      final String text => int.tryParse(text.trim()) ?? 0,
      _ => 0,
    };
    if (value == null || size == null) {
      return null;
    }
    if (size < 1) {
      throw ConfigException(
        'DB_STATEMENT_CACHE_SIZE (statement_cache_size of connection '
        '[$connection]) must be a whole number of at least 1, got "$value".',
      );
    }
    return size;
  }

  /// How many short reads may use one connection at once when its options do
  /// not say, as those of a connection an application makes itself. 0, none,
  /// with `dart:io`; with `DARAVEL_ENGINE=native` what [setting] says
  /// (`DB_PGSQL_SHARED_READS` or `DB_MYSQL_SHARED_READS`), and 8 without it.
  /// Both are read from [env], or else from the environment of the process. The
  /// engine that is set decides, in every process that has it: also in a
  /// worker, and where the native engine cannot run and `dart:io` serves in its
  /// place.
  static int defaultSharedReads(Env? env, {required String setting}) {
    String? read(String name) =>
        env?.maybeString(name) ?? Platform.environment[name];
    if (read('DARAVEL_ENGINE')?.trim() != 'native') {
      return 0;
    }
    final text = read(setting)?.trim() ?? '';
    final reads = text.isEmpty ? 8 : int.tryParse(text);
    if (reads == null || reads < 0) {
      throw ConfigException(
        '$setting must be a whole number, or 0 to give each query a '
        'connection to itself, got "$text".',
      );
    }
    return reads;
  }

  /// The `shared_reads` option of a MySQL or MariaDB connection
  /// (`DB_MYSQL_SHARED_READS`): how many short reads may use one connection at
  /// once, a whole number, given as a number or its text; [orElse] when it is
  /// not set. Anything else is a [ConfigException] naming [connection].
  static int mysqlSharedReadsOption(
    Object? value, {
    required String connection,
    int orElse = 0,
  }) {
    final text = '${value ?? ''}'.trim();
    final reads = text.isEmpty ? orElse : int.tryParse(text);
    if (reads == null || reads < 0) {
      throw ConfigException(
        'DB_MYSQL_SHARED_READS (shared_reads of connection [$connection]) '
        'must be a whole number, or 0 to give each query a connection to '
        'itself, got "$value".',
      );
    }
    return reads;
  }

  /// The `server_public_key` option of a MySQL connection
  /// (`DB_MYSQL_SERVER_PUBLIC_KEY`, or `server_public_key` in `DB_URL`):
  /// the path of a PEM file with the server's RSA public key, as PDO's
  /// `MYSQL_ATTR_SERVER_PUBLIC_KEY` and the `mysql` client's
  /// `--server-public-key-path`. Gives the key's PEM block alone, from its
  /// `BEGIN` line to its `END` line (the first block, without the text
  /// around it); null when it is not set (null, empty or blank).
  ///
  /// A file that cannot be read, or that holds no RSA public key in PEM
  /// (`BEGIN PUBLIC KEY`, as the server's `public_key.pem`, or
  /// `BEGIN RSA PUBLIC KEY`) that the MySQL client can encrypt with (an
  /// odd modulus of 1024 to 16384 bits, an odd exponent from 3, strict
  /// DER), is a [ConfigException] naming [connection]
  /// and the file: [check] reports it at boot for the default connection,
  /// and the driver throws it when it is made for any other.
  static String? serverPublicKeyOption(
    Object? path, {
    required String connection,
  }) {
    final file = path?.toString().trim() ?? '';
    if (file.isEmpty) {
      return null;
    }
    const setting = 'DB_MYSQL_SERVER_PUBLIC_KEY';
    String notAKey(String problem) =>
        '$setting (server_public_key of connection [$connection]) "$file" '
        'is not an RSA public key in PEM ($problem); give the server\'s '
        'public_key.pem (SHOW STATUS LIKE \'Caching_sha2_password_rsa_'
        'public_key\').';
    final List<int> bytes;
    try {
      bytes = File(file).readAsBytesSync();
    } on FileSystemException catch (error) {
      throw ConfigException(
        '$setting (server_public_key of connection [$connection]) "$file" '
        'cannot be read: ${error.osError?.message ?? error.message}.',
      );
    }
    final String pem;
    try {
      pem = utf8.decode(bytes);
    } on FormatException {
      // Binary, a DER file or an encrypted one: not UTF-8 text.
      throw ConfigException(notAKey('the file is not text'));
    }
    final key = rsaPublicKey(pem);
    if (key.block case final block?) {
      return block;
    }
    throw ConfigException(notAKey(key.problem!));
  }

  /// The PEM block of the RSA public key in [pem] with the rules of
  /// [serverPublicKeyOption] (the key itself rather than a file): for a
  /// driver given its key directly, so that both ways agree. A [pem] that
  /// holds none is a [ConfigException] naming [connection].
  static String serverPublicKeyPem(String pem, {required String connection}) {
    final key = rsaPublicKey(pem);
    if (key.block case final block?) {
      return block;
    }
    throw ConfigException(
      'The server public key of connection [$connection] is not an RSA '
      "public key in PEM (${key.problem}); give the server's "
      "public_key.pem (SHOW STATUS LIKE 'Caching_sha2_password_rsa_"
      "public_key').",
    );
  }

  /// The `public_key_retrieval` option of a MySQL connection
  /// (`DB_MYSQL_PUBLIC_KEY_RETRIEVAL`, or `public_key_retrieval` in
  /// `DB_URL`): whether, without TLS, the client may ask the server for
  /// its RSA public key, as the `mysql` client's `--get-server-public-key`.
  /// `true`/`false`, `1`/`0`, `yes`/`no` or `on`/`off` (any case); null
  /// when it is not set (null, empty or blank), so the driver's default
  /// applies. Anything else is a [ConfigException] naming [connection] and
  /// the value, reported as [serverPublicKeyOption]'s.
  static bool? publicKeyRetrievalOption(
    Object? value, {
    required String connection,
  }) {
    switch (value) {
      case null:
        return null;
      case final bool flag:
        return flag;
      case 1:
        return true;
      case 0:
        return false;
      case final String text:
        switch (text.trim().toLowerCase()) {
          case '':
            return null;
          case 'true' || '1' || 'yes' || 'on':
            return true;
          case 'false' || '0' || 'no' || 'off':
            return false;
        }
    }
    throw ConfigException(
      'DB_MYSQL_PUBLIC_KEY_RETRIEVAL (public_key_retrieval of connection '
      '[$connection]) must be true or false, got "$value".',
    );
  }

  /// The [defaultConnection] and every named connection.
  const DatabaseConfig({
    required this.defaultConnection,
    required this.connections,
    this.logConnections = false,
  });

  /// Reads `DB_*` variables. `DB_CONNECTION` selects the default connection
  /// (`sqlite` by default). Relative SQLite paths resolve against [basePath].
  factory DatabaseConfig.fromEnv(Env env, {required String basePath}) {
    final defaultConnection = env.string('DB_CONNECTION', 'sqlite');
    final database = env.maybeString('DB_DATABASE');

    final sqlitePath = switch (database) {
      null || '' => p.join(basePath, 'database', 'database.sqlite'),
      ':memory:' => ':memory:',
      final value when value.startsWith('file:') || p.isAbsolute(value) =>
        value,
      final value => p.join(basePath, value),
    };

    // Seconds, or `off`; `Migrator` reads it.
    final migrationLock = env.maybeString('DB_MIGRATION_LOCK_TIMEOUT');

    final connections = <String, ConnectionConfig>{
      'sqlite': ConnectionConfig(
        driver: 'sqlite',
        database: sqlitePath,
        options: <String, Object?>{'migration_lock_timeout': ?migrationLock},
      ),
      'pgsql': ConnectionConfig(
        driver: 'pgsql',
        database: database ?? 'daravel',
        host: env.string('DB_HOST', '127.0.0.1'),
        port: env.integer('DB_PORT', 5432),
        username: _orNull(env, 'DB_USERNAME'),
        password: _orNull(env, 'DB_PASSWORD'),
        options: <String, Object?>{
          'pool': env.integer('DB_POOL_SIZE', 10),
          // Unset stays null: with a CA and no mode, the driver verifies.
          'sslmode': env.maybeString('DB_SSLMODE'),
          // As Laravel's PostgresConnector passes them to libpq: the CA
          // that signed the server's certificate, and a client certificate
          // with its key (PEM paths).
          'sslrootcert': env.maybeString('DB_SSLROOTCERT'),
          'sslcert': env.maybeString('DB_SSLCERT'),
          'sslkey': env.maybeString('DB_SSLKEY'),
          // Seconds; 0 for none. The drivers' defaults apply when unset.
          'connect_timeout': env.maybeString('DB_CONNECT_TIMEOUT'),
          'query_timeout': env.maybeString('DB_QUERY_TIMEOUT'),
          'migration_lock_timeout': ?migrationLock,
          // Seconds; unset or 0 for none (the server's setting).
          'idle_transaction_timeout': env.maybeString(
            'DB_IDLE_TRANSACTION_TIMEOUT',
          ),
          // How many short reads may use one connection at once.
          'shared_reads': env.maybeString('DB_PGSQL_SHARED_READS'),
          // `package` for the client of package:postgres.
          'client': env.maybeString('DB_PGSQL_CLIENT'),
          // How the server may ask for the password, as libpq's
          // `require_auth`.
          'require_auth': env.maybeString('DB_REQUIRE_AUTH'),
          'statement_cache_size': env.maybeString('DB_STATEMENT_CACHE_SIZE'),
          // Laravel's 'search_path' (8 calls it 'schema').
          'search_path':
              env.maybeString('DB_SEARCH_PATH') ?? env.maybeString('DB_SCHEMA'),
        },
      ),
      // MySQL and MariaDB (Laravel 11+ names both); the driver comes from
      // package:daravel_mysql (`withDatabaseDriver`).
      for (final driver in ['mysql', 'mariadb'])
        driver: ConnectionConfig(
          driver: driver,
          database: database ?? 'daravel',
          host: env.string('DB_HOST', '127.0.0.1'),
          port: env.integer('DB_PORT', 3306),
          username: _orNull(env, 'DB_USERNAME'),
          password: _orNull(env, 'DB_PASSWORD'),
          options: <String, Object?>{
            'pool': env.integer('DB_POOL_SIZE', 10),
            // The file of the server's Unix socket, in place of the host.
            'unix_socket': _orNull(env, 'DB_SOCKET'),
            // Unset stays null: with a CA and no mode, the driver verifies
            // the server, as PDO MySQL does with MYSQL_ATTR_SSL_CA.
            'sslmode': env.maybeString('DB_SSLMODE'),
            // Laravel's config/database.php names the CA MYSQL_ATTR_SSL_CA.
            // `DB_SSLROOTCERT=` names none.
            'sslrootcert': switch (env.maybeString('DB_SSLROOTCERT')) {
              null || '' => env.maybeString('MYSQL_ATTR_SSL_CA'),
              final path => path,
            },
            'connect_timeout': env.maybeString('DB_CONNECT_TIMEOUT'),
            'query_timeout': env.maybeString('DB_QUERY_TIMEOUT'),
            'migration_lock_timeout': ?migrationLock,
            'idle_transaction_timeout': env.maybeString(
              'DB_IDLE_TRANSACTION_TIMEOUT',
            ),
            'charset': env.string('DB_CHARSET', 'utf8mb4'),
            'collation': env.string('DB_COLLATION', 'utf8mb4_unicode_ci'),
            'timezone': env.maybeString('DB_TIMEZONE'),
            // Laravel's 'strict', 'modes' and 'isolation_level'.
            'strict': env.maybeString('DB_STRICT'),
            'modes': env.maybeString('DB_SQL_MODES'),
            'isolation_level': env.maybeString('DB_ISOLATION_LEVEL'),
            // Prepared statements each pooled connection keeps; the
            // driver's default (32) applies when unset.
            'statement_cache_size': env.maybeString('DB_STATEMENT_CACHE_SIZE'),
            // How many short reads may use one connection at once.
            'shared_reads': env.maybeString('DB_MYSQL_SHARED_READS'),
            // Laravel's PDO::MYSQL_ATTR_INIT_COMMAND: statements, separated
            // by `;`, run on every new connection.
            'init_commands': env.maybeString('DB_INIT_COMMANDS'),
            // Without TLS: the server's RSA public key (a PEM file) for
            // caching_sha2_password, as PDO's MYSQL_ATTR_SERVER_PUBLIC_KEY,
            // and whether the key may be asked of the server instead.
            'server_public_key': env.maybeString('DB_MYSQL_SERVER_PUBLIC_KEY'),
            'public_key_retrieval': env.maybeString(
              'DB_MYSQL_PUBLIC_KEY_RETRIEVAL',
            ),
          },
        ),
    };
    // Laravel 12 gives every connection `'url' => env('DB_URL')`.
    final url = _orNull(env, 'DB_URL');
    return DatabaseConfig(
      defaultConnection: defaultConnection,
      logConnections: env.boolean('DB_LOG_CONNECTIONS', false),
      connections: url == null || url.isEmpty
          ? connections
          : {
              for (final MapEntry(:key, :value) in connections.entries)
                // A connection the URL turns into another driver starts
                // from that driver's own: its settings (the MySQL key
                // pin, its CA, PostgreSQL's search path) come with it, and
                // another driver's do not.
                key:
                    (switch (ConnectionConfig.driverOfUrl(url)) {
                      final driver?
                          when driver != value.driver &&
                              connections.containsKey(driver) =>
                        connections[driver]!,
                      _ => value,
                    }).withUrl(
                      url,
                      basePath: basePath,
                      pool: env.integer('DB_POOL_SIZE', 10),
                    ),
            },
    );
  }

  /// The connection used when none is named (`DB_CONNECTION`).
  final String defaultConnection;

  /// The connections by name.
  final Map<String, ConnectionConfig> connections;

  /// Whether a connection that opens or closes is logged at `debug`
  /// (`DB_LOG_CONNECTIONS`). Off by default: a new project logs at `debug`
  /// to the console, and the two lines were part of the output of every
  /// test, `migrate` and `tinker`. A connection that fails to close is
  /// logged as a warning either way.
  final bool logConnections;

  /// Whether the default connection is a SQLite *file* that [isolates]
  /// isolates would share. It works (WAL, `busy_timeout`), but a writer
  /// waiting for another isolate's lock blocks its whole event loop, since
  /// SQLite calls are synchronous: for production with several isolates,
  /// PostgreSQL (or MySQL) is the database to use.
  bool sharesSqliteFile(int isolates) {
    final connection = connections[defaultConnection];
    return isolates > 1 &&
        connection?.driver == 'sqlite' &&
        connection?.database != ':memory:';
  }

  /// This configuration with [extra] connections added (or replacing ones
  /// of the same name).
  DatabaseConfig withConnections(Map<String, ConnectionConfig> extra) =>
      extra.isEmpty
      ? this
      : DatabaseConfig(
          defaultConnection: defaultConnection,
          logConnections: logConnections,
          connections: <String, ConnectionConfig>{...connections, ...extra},
        );

  @override
  String get key => 'database';

  @override
  Map<String, Object?> toMap() => <String, Object?>{
    'default': defaultConnection,
    'log_connections': logConnections,
    'connections': <String, Object?>{
      for (final entry in connections.entries) entry.key: entry.value.toMap(),
    },
  };
}

/// The value of [key], or null where `env()` of Laravel reads none: many a
/// `.env` has `DB_PASSWORD=null`.
String? _orNull(Env env, String key) => switch (env.maybeString(key)) {
  final value? when !_nulls.contains(value.toLowerCase()) => value,
  _ => null,
};

const _nulls = {'null', '(null)'};
