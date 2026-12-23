import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;

/// A value of a Laravel `config/*.php` file: [text], null for none, or
/// [unread] when it is PHP that [LaravelConnection] does not evaluate.
typedef LaravelValue = ({String? text, String? unread});

const LaravelValue _none = (text: null, unread: null);

/// What a Laravel project says about one database connection: the block of
/// `config/database.php`, with `env()` read from its `.env`.
///
/// No PHP runs. Read are strings, `null`, `env('KEY', default)` and the path
/// helpers (`base_path('x')`, `storage_path('x')`, ...); anything else is
/// reported as not read. Without the file, or without the block, the
/// connection is the one Laravel's own `config/database.php` describes.
final class LaravelConnection {
  /// The connection [name] of the project at [root], whose `.env` holds
  /// [env].
  LaravelConnection(this.root, this.name, this.env) {
    final file = File(p.join(root, 'config', 'database.php'));
    if (file.existsSync()) {
      _block = _blockOf(_withoutComments(file.readAsStringSync()), name);
    }
  }

  /// The Laravel project.
  final String root;

  /// The connection's name (`DB_CONNECTION`).
  final String name;

  /// The project's `.env`.
  final Map<String, String> env;

  String? _block;

  static const Map<String, String> _directories = {
    'base_path': '',
    'app_path': 'app',
    'config_path': 'config',
    'database_path': 'database',
    'public_path': 'public',
    'resource_path': 'resources',
    'storage_path': 'storage',
  };

  /// The `DB_URL` of the connection (`DATABASE_URL` in the
  /// `config/database.php` of Laravel 8 to 10).
  String? get url => _block == null
      ? _fromEnv('DB_URL').text
      : _read(RegExp(r'''['"]url['"]\s*=>\s*''')).text;

  /// The value of the option [key], such as `sslmode`.
  LaravelValue option(String key) =>
      _read(RegExp('''['"]${RegExp.escape(key)}['"]\\s*=>\\s*'''));

  /// The value of the PDO option `MYSQL_ATTR_[attribute]`, by its old name
  /// or as `Pdo\Mysql::ATTR_[attribute]`.
  LaravelValue attribute(String attribute) =>
      _read(RegExp('ATTR_$attribute\\s*\\)?\\s*=>\\s*'));

  /// [path] as an absolute one: PHP reads a relative one from the directory
  /// it runs in, the project for `artisan` and `public` for a web request.
  String file(String path) {
    if (p.isAbsolute(path)) {
      return path;
    }
    final inPublic = p.normalize(p.join(root, 'public', path));
    final inRoot = p.normalize(p.join(root, path));
    return !File(inRoot).existsSync() && File(inPublic).existsSync()
        ? inPublic
        : inRoot;
  }

  LaravelValue _read(RegExp key) {
    final block = _block;
    final match = block == null ? null : key.firstMatch(block);
    return match == null
        ? _none
        : _evaluate(_expression(block!, match.end).trim());
  }

  LaravelValue _fromEnv(String key) => (text: _present(env[key]), unread: null);

  /// [value], or null for what Laravel's `env()` and `array_filter` make
  /// none of.
  static String? _present(String? value) =>
      switch (value?.trim().toLowerCase()) {
        null || '' || 'null' || '(null)' || 'empty' || '(empty)' => null,
        'false' || '(false)' => null,
        _ => value!.trim(),
      };

  LaravelValue _evaluate(String code) {
    final literal = _literal(code);
    if (literal != null) {
      return (text: literal.isEmpty ? null : literal, unread: null);
    }
    if (const {'null', 'false'}.contains(code.toLowerCase())) {
      return _none;
    }
    if (code.toLowerCase() == 'true') {
      return (text: 'true', unread: null);
    }
    final call = RegExp(r'^\\?(\w+)\s*\(').firstMatch(code);
    if (call != null) {
      final arguments = <String>[];
      var at = call.end;
      while (at < code.length) {
        final argument = _expression(code, at);
        arguments.add(argument.trim());
        at += argument.length;
        if (at >= code.length || code[at] != ',') {
          break;
        }
        at++;
      }
      // Nothing behind the call: `env('A') ?: 'b'` is not this call's value.
      if (at == code.length - 1 && code[at] == ')') {
        final function = call[1]!;
        final first = _literal(arguments.first);
        if (function == 'env' && first != null) {
          // Set but empty is not missing: the default is not used.
          return env.containsKey(first)
              ? _fromEnv(first)
              : arguments.length > 1 && arguments[1].isNotEmpty
              ? _evaluate(arguments[1])
              : _none;
        }
        if (_directories[function] case final directory?) {
          final inner = _evaluate(arguments.first);
          if (inner.text case final path?) {
            return (
              text: p.normalize(
                p.join(root, directory, path.replaceFirst(RegExp('^/+'), '')),
              ),
              unread: null,
            );
          }
        }
      }
    }
    // An expression around variables that are not set has nothing to say.
    final names = RegExp(r'''\benv\(\s*['"](\w+)['"]''')
        .allMatches(code)
        .map((m) => m[1]!);
    return names.isNotEmpty && names.every((n) => _present(env[n]) == null)
        ? _none
        : (text: null, unread: code);
  }

  /// The string [code] is, when it is one literal without a variable.
  static String? _literal(String code) {
    if (code.length < 2 ||
        (code[0] != "'" && code[0] != '"') ||
        _stringEnd(code, 0) != code.length) {
      return null;
    }
    final text = code.substring(1, code.length - 1);
    return code[0] == '"' && text.contains(r'$')
        ? null
        : text.replaceAllMapped(RegExp(r'''\\(['"\\])'''), (m) => m[1]!);
  }

  /// Where the string that starts at [start] ends (after its quote).
  static int _stringEnd(String code, int start) {
    for (var i = start + 1; i < code.length; i++) {
      if (code[i] == r'\') {
        i++;
      } else if (code[i] == code[start]) {
        return i + 1;
      }
    }
    return code.length;
  }

  /// The expression at [start]: up to the `,` or the closing bracket that is
  /// not its own.
  static String _expression(String code, int start) {
    var depth = 0;
    var i = start;
    while (i < code.length) {
      final c = code[i];
      if (c == "'" || c == '"') {
        i = _stringEnd(code, i);
        continue;
      }
      if (c == '[' || c == '(' || c == '{') {
        depth++;
      } else if (c == ']' || c == ')' || c == '}') {
        if (depth == 0) {
          break;
        }
        depth--;
      } else if (depth == 0 && (c == ',' || c == ';')) {
        break;
      }
      i++;
    }
    return code.substring(start, i);
  }

  /// The array of the connection [name] in [code], or null.
  static String? _blockOf(String code, String name) {
    final connections = RegExp(r'''['"]connections['"]\s*=>\s*''')
        .firstMatch(code);
    if (connections == null) {
      return null;
    }
    final all = _expression(code, connections.end);
    final match = RegExp(
      '''['"]${RegExp.escape(name)}['"]\\s*=>\\s*(?=\\[|array\\b)''',
    ).firstMatch(all);
    return match == null ? null : _expression(all, match.end);
  }

  /// [code] with its comments blanked out; strings are kept.
  static String _withoutComments(String code) {
    final out = StringBuffer();
    var i = 0;
    while (i < code.length) {
      final c = code[i];
      if (c == "'" || c == '"') {
        final end = _stringEnd(code, i);
        out.write(code.substring(i, end));
        i = end;
      } else if (code.startsWith('/*', i)) {
        final end = code.indexOf('*/', i + 2);
        i = end < 0 ? code.length : end + 2;
        out.write(' ');
      } else if (code.startsWith('//', i) ||
          (c == '#' && !code.startsWith('#[', i))) {
        final end = code.indexOf('\n', i);
        i = end < 0 ? code.length : end;
      } else {
        out.write(c);
        i++;
      }
    }
    return '$out';
  }
}

/// How a Laravel application's database connection uses TLS, as the settings
/// Daravel reads.
final class LaravelDatabaseTls {
  LaravelDatabaseTls._(this._own);

  /// Reads it for [connection], whose driver is [driver] (`pgsql`, `mysql`
  /// or `mariadb`) and whose `DB_URL` has the query parameters [query].
  /// [own] is the `.env` of this project: a file it names stands in for one
  /// of Laravel that cannot be found or read out.
  factory LaravelDatabaseTls.of(
    LaravelConnection connection,
    String driver, {
    Map<String, String> query = const {},
    Map<String, String> own = const {},
  }) {
    final tls = LaravelDatabaseTls._(own);
    if (driver == 'pgsql') {
      tls._postgres(connection, query);
    } else {
      tls._mysql(connection, query);
    }
    return tls;
  }

  /// The settings of `.env` this describes; empty ones have no value there.
  static const Set<String> keys = {
    'DB_SSLMODE',
    'DB_SSLROOTCERT',
    'DB_SSLCERT',
    'DB_SSLKEY',
  };

  /// `DB_SSLMODE` and the files that go with it; empty for no TLS.
  final Map<String, String> settings = {};

  /// Whether Laravel encrypts when the server can and goes on without when
  /// not (`prefer`, its default for PostgreSQL). Daravel has no such mode.
  bool prefers = false;

  final Map<String, String> _own;

  /// What the settings do not say, and what to do about it.
  final List<(String, String)> warnings = [];

  /// The modes from the weakest to the strictest, by libpq's names and
  /// MySQL's.
  static int strictness(String? mode) =>
      switch (mode?.trim().toLowerCase().replaceAll('_', '-')) {
        null || '' || 'disable' || 'disabled' => 0,
        'allow' || 'prefer' || 'preferred' => 1,
        'require' || 'required' => 2,
        _ => 3,
      };

  /// [strictness] of what the [env] of a Daravel application asks of a
  /// [driver]: a CA alone means that the server is checked, and on MySQL and
  /// MariaDB so does one with any mode but `disable`.
  static int strictnessOf(Map<String, String> env, String driver) {
    final mode = strictness(env['DB_SSLMODE']);
    final hasCa = [
      'DB_SSLROOTCERT',
      if (driver != 'pgsql') 'MYSQL_ATTR_SSL_CA',
    ].any((key) => (env[key] ?? '').isNotEmpty);
    final unset = (env['DB_SSLMODE'] ?? '').trim().isEmpty;
    return hasCa && (unset || (driver != 'pgsql' && mode > 0)) ? 3 : mode;
  }

  /// The first of [values] with a text, else the first that was not read.
  static LaravelValue _first(List<LaravelValue> values) => values.firstWhere(
    (v) => v.text != null,
    orElse: () =>
        values.firstWhere((v) => v.unread != null, orElse: () => _none),
  );

  /// Takes the file [key] of this project's own `.env`; false without one.
  bool _useOwn(String key) {
    final file = _own[key] ?? '';
    if (file.isEmpty) {
      return false;
    }
    settings[key] = file;
    return true;
  }

  void _file(LaravelConnection from, String key, LaravelValue value) {
    if (value.unread case final code? when !_useOwn(key)) {
      warnings.add((
        'config/database.php names a TLS file by PHP that is not read here: '
            '$code',
        'Set $key in the .env of this project.',
      ));
    }
    if (value.text case final path?) {
      final file = from.file(path);
      if (File(file).existsSync()) {
        settings[key] = file;
      } else if (!File(_own[key] ?? '').existsSync() || !_useOwn(key)) {
        settings[key] = file;
        warnings.add((
          '$file is not on this machine',
          'The Laravel application reads it for TLS to the database. Put it '
              'there, or set $key to where it is.',
        ));
      }
    }
  }

  void _mysql(LaravelConnection from, Map<String, String> query) {
    final ca = _first([
      from.attribute('SSL_CA'),
      from._fromEnv('MYSQL_ATTR_SSL_CA'),
      (text: query['sslrootcert'], unread: null),
      from._fromEnv('DB_SSLROOTCERT'),
    ]);
    final directory = from.attribute('SSL_CAPATH') != _none;
    final certificate =
        from.attribute('SSL_CERT') != _none ||
        from.attribute('SSL_KEY') != _none;
    final mode = query['sslmode'] ?? from._fromEnv('DB_SSLMODE').text;
    if (ca.text != null && _checksNothing(from)) {
      settings['DB_SSLMODE'] = 'require';
      warnings.add((
        'Laravel does not check the certificate of the database server '
            '(MYSQL_ATTR_SSL_VERIFY_SERVER_CERT is false)',
        'The connection is encrypted here too, and checked as little '
            '(DB_SSLMODE=require). DB_SSLMODE=verify-full with '
            'DB_SSLROOTCERT=${from.file(ca.text!)} checks it.',
      ));
    } else if (ca != _none || directory || certificate) {
      // As PDO MySQL: with any of them the server is verified.
      settings['DB_SSLMODE'] = 'verify-full';
      _file(from, 'DB_SSLROOTCERT', ca);
    } else if (mode != null) {
      settings['DB_SSLMODE'] = mode;
    }
    final caIsOwn = ca == _none && (directory || certificate)
        ? _useOwn('DB_SSLROOTCERT')
        : false;
    if (directory && ca == _none && !caIsOwn) {
      warnings.add((
        'Laravel reads the CA of the database server from a directory '
            '(MYSQL_ATTR_SSL_CAPATH)',
        'Set DB_SSLROOTCERT to the file of the CA in the .env of this '
            'project.',
      ));
    }
    if (certificate) {
      warnings.add((
        'Laravel shows the database server a client certificate '
            '(MYSQL_ATTR_SSL_CERT)',
        'Daravel has none on MySQL and MariaDB: a database user that must '
            'show one (REQUIRE X509) cannot log in.',
      ));
    }
  }

  /// Whether `MYSQL_ATTR_SSL_VERIFY_SERVER_CERT` is there and false. Not
  /// inside `array_filter`, which drops a false one: PDO then checks.
  static bool _checksNothing(LaravelConnection from) {
    final block = from._block;
    return block != null &&
        block.contains(RegExp(r'ATTR_SSL_VERIFY_SERVER_CERT\s*\)?\s*=>')) &&
        !block.contains(RegExp(r'\barray_filter\s*\(')) &&
        from.attribute('SSL_VERIFY_SERVER_CERT') == _none;
  }

  void _postgres(LaravelConnection from, Map<String, String> query) {
    LaravelValue value(String key, String env) => query[key] != null
        ? (text: query[key], unread: null)
        : _first([from.option(key), from._fromEnv(env)]);
    final configured = from.option('sslmode');
    if (configured.unread case final code?) {
      warnings.add((
        'config/database.php sets sslmode by PHP that is not read here: '
            '$code',
        'Set DB_SSLMODE in the .env of this project.',
      ));
    }
    // A DB_SSLMODE that config/database.php does not read (up to Laravel 12
    // it holds 'prefer') still says what was wanted.
    final inEnv = from._fromEnv('DB_SSLMODE').text;
    var mode =
        query['sslmode'] ??
        (strictness(inEnv) > strictness(configured.text)
            ? inEnv
            : configured.text ?? inEnv) ??
        'prefer';
    final ca = value('sslrootcert', 'DB_SSLROOTCERT');
    final hasCa = ca != _none;
    switch (strictness(mode)) {
      case 0:
        settings['DB_SSLMODE'] = 'disable';
        return;
      case 1:
        prefers = true;
      case 2 when !hasCa:
        settings['DB_SSLMODE'] = 'require';
      default:
        // libpq checks the chain for `require` with a CA and for
        // `verify-ca`; Daravel checks the host name with it.
        if (strictness(mode) < 3 || mode.toLowerCase().endsWith('ca')) {
          warnings.add((
            'Laravel checks the certificate of the database server, but not '
                'its host name (sslmode $mode)',
            'Daravel checks both (DB_SSLMODE=verify-full): DB_HOST must be a '
                'name the certificate has.',
          ));
          mode = 'verify-full';
        }
        settings['DB_SSLMODE'] = mode;
        // `system`: the CAs of the machine, which are Daravel's default.
        if (ca.text != 'system') {
          _file(from, 'DB_SSLROOTCERT', ca);
        }
        if (!hasCa && !_useOwn('DB_SSLROOTCERT')) {
          warnings.add((
            'Laravel checks the certificate of the database server without '
                'naming a CA',
            'libpq then reads ~/.postgresql/root.crt, and Daravel the CAs of '
                'the machine: set DB_SSLROOTCERT when the CA is another.',
          ));
        }
    }
    _file(from, 'DB_SSLCERT', value('sslcert', 'DB_SSLCERT'));
    _file(from, 'DB_SSLKEY', value('sslkey', 'DB_SSLKEY'));
  }
}

/// The parameters of a `DB_URL` that [LaravelDatabaseTls] turns into
/// settings of their own.
const Set<String> _tlsParameters = {
  'sslmode',
  'sslrootcert',
  'sslcert',
  'sslkey',
};

/// [url] without its TLS parameters, and those parameters.
({String url, Map<String, String> tls}) splitTlsOfUrl(String url) {
  final uri = Uri.tryParse(url);
  final tls = {
    for (final MapEntry(:key, :value)
        in (uri?.queryParameters ?? const <String, String>{}).entries)
      if (_tlsParameters.contains(key) && value.isNotEmpty) key: value,
  };
  final mark = url.indexOf('?');
  if (uri == null || tls.isEmpty || mark < 0) {
    return (url: url, tls: const {});
  }
  // The text itself, so what stays is not encoded another way.
  final kept = url
      .substring(mark + 1)
      .split('&')
      .where((part) => !_tlsParameters.contains(part.split('=').first));
  return (
    url: url.substring(0, mark) + (kept.isEmpty ? '' : '?${kept.join('&')}'),
    tls: tls,
  );
}

/// The driver of a `DB_URL`, when it is one of a server Daravel supports.
String? serverOfUrl(String url) => switch (ConnectionConfig.driverOfUrl(url)) {
  final driver? when const {'pgsql', 'mysql', 'mariadb'}.contains(driver) =>
    driver,
  _ => null,
};
