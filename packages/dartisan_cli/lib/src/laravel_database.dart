import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;

/// A value of `config/database.php`: [text], null for none (what PHP takes
/// for false). [read] is false when adopt does not know the value.
typedef LaravelValue = ({String? text, bool read});

const LaravelValue _none = (text: null, read: true);
const LaravelValue _notRead = (text: null, read: false);

/// Stands for PHP's null where that is told apart from false.
const LaravelValue _null = (text: '', read: true);

/// What a Laravel project says about one database connection: its entry in
/// `config/database.php`, with `env()` read from its `.env`.
///
/// No PHP runs. Read are plain arrays, literals, `env('KEY')` and
/// `env('KEY', literal)`, and around the PDO options what Laravel's own files
/// (8 to 13) have there. Whatever else stands there is not read, never
/// guessed. A connection that is not in the
/// file is the one of Laravel's own file, as Laravel 11 and newer take it.
final class LaravelConnection {
  /// The connection [name] of the project at [root], whose `.env` holds
  /// [env].
  LaravelConnection(this.root, this.name, this.env) {
    final file = File(p.join(root, 'config', 'database.php'));
    if (!file.existsSync()) {
      return;
    }
    var source = '';
    try {
      source = file.readAsStringSync();
    } on FileSystemException {
      // Not UTF-8, or not for this user: nothing of it is read.
    }
    final config = _array(_returned(source));
    final connections = config == null
        ? null
        : _array(config['connections'] ?? '[]');
    if (connections != null && !connections.containsKey(name)) {
      return;
    }
    _isStock = false;
    final block = _array(connections?[name] ?? '');
    isRead =
        block != null &&
        // Over the connection's own values, for its reads or its writes.
        ['read', 'write'].every(
          (key) =>
              !block.containsKey(key) ||
              (_array(block[key]!)?.keys.every((k) => !_tls.contains(k)) ??
                  false),
        );
    _block = block ?? const {};
    _options = _pdoOptions(_block['options'] ?? '[]');
  }

  /// The Laravel project.
  final String root;

  /// The connection's name (`DB_CONNECTION`).
  final String name;

  /// The project's `.env`.
  final Map<String, String> env;

  /// Whether the connection is a plain array; else no value of it is read.
  bool isRead = true;

  bool _isStock = true;
  Map<String, String> _block = const {};

  /// The PDO options by what follows `ATTR_`; null when they are not read.
  Map<String, String>? _options = const {};

  /// What the `array_filter` around the options drops: null alone, every
  /// false value, or nothing without one.
  bool _dropsNull = false;
  bool _dropsFalse = false;

  static const Set<String> _tls = {
    'url',
    'options',
    'sslmode',
    'sslrootcert',
    'sslcert',
    'sslkey',
  };

  /// The `DB_URL` of the connection (`DATABASE_URL` in the
  /// `config/database.php` of Laravel 8 to 10).
  LaravelValue get url => _isStock ? fromEnv('DB_URL') : option('url');

  /// The value of the option [key], such as `sslmode`.
  LaravelValue option(String key) =>
      isRead ? _evaluate(_block[key] ?? 'null') : _notRead;

  /// The value of the PDO option `MYSQL_ATTR_[attribute]`, by its old name
  /// or as `Pdo\Mysql::ATTR_[attribute]`.
  LaravelValue attribute(String attribute) => switch (_options) {
    final options? when isRead => _evaluate(options[attribute] ?? 'null'),
    _ => _notRead,
  };

  /// Whether `MYSQL_ATTR_SSL_VERIFY_SERVER_CERT` is there and false, after
  /// the `array_filter` around the options.
  bool get checksNothing {
    final code = _options?['SSL_VERIFY_SERVER_CERT'];
    return code != null &&
        !_dropsFalse &&
        _evaluate(code) == _none &&
        !(_dropsNull && _evaluate(code, ofNull: _null) == _null);
  }

  /// The variable [key] of the `.env`, as Laravel's `env()` returns it, with
  /// [ofNull] for null.
  LaravelValue fromEnv(String key, {LaravelValue ofNull = _none}) =>
      switch (env[key]?.toLowerCase()) {
        null || 'null' || '(null)' => ofNull,
        '' || '0' || 'empty' || '(empty)' || 'false' || '(false)' => _none,
        _ => (text: env[key], read: true),
      };

  /// [path] as an absolute one: PHP reads a relative one from the directory
  /// it runs in, the project for `artisan` and `public` for a web request.
  String file(String path) {
    final inPublic = p.normalize(p.join(root, 'public', path));
    final inRoot = p.normalize(p.join(root, path));
    return !File(inRoot).existsSync() && File(inPublic).existsSync()
        ? inPublic
        : inRoot;
  }

  LaravelValue _evaluate(String code, {LaravelValue ofNull = _none}) {
    if (_literal(code, ofNull) case final value?) {
      return value;
    }
    final call = RegExp(r'^\\?env\(').firstMatch(code);
    if (call == null) {
      return _notRead;
    }
    final key = _expression(code, call.end);
    var end = call.end + key.length;
    LaravelValue? fallback = ofNull;
    if (code.startsWith(',', end)) {
      final second = _expression(code, end + 1);
      end += 1 + second.length;
      fallback = _literal(second.trim(), ofNull);
    }
    final variable = _string(key.trim());
    // Nothing behind the call: `env('A') ?: 'b'` is not its value.
    if (variable == null || fallback == null || code.substring(end) != ')') {
      return _notRead;
    }
    // Set but empty is not missing: the default is not used.
    return env.containsKey(variable)
        ? fromEnv(variable, ofNull: ofNull)
        : fallback;
  }

  /// The value of [code] when it is a literal, else null.
  static LaravelValue? _literal(String code, LaravelValue ofNull) {
    final text = _string(code);
    return switch (text ?? code.toLowerCase()) {
      '' when text == null => null,
      '' || '0' => _none,
      'null' when text == null => ofNull,
      'false' when text == null => _none,
      final value
          when text != null || RegExp(r'^(\d+|true)$').hasMatch(value) =>
        (text: value, read: true),
      _ => null,
    };
  }

  /// The text of [code] when it is one string literal, else null: one in
  /// double quotes only without a variable or an escape.
  static String? _string(String code) {
    if (!code.startsWith(RegExp('[\'"]')) ||
        _stringEnd(code, 0) != code.length ||
        code.length < 2 ||
        !code.endsWith(code[0])) {
      return null;
    }
    final text = code.substring(1, code.length - 1);
    return code[0] == "'"
        ? text.replaceAllMapped(RegExp(r"\\(['\\])"), (m) => m[1]!)
        : text.contains(RegExp(r'[$\\]'))
        ? null
        : text;
  }

  Map<String, String>? _pdoOptions(String code) {
    /// The groups of [pattern] when all of [code] is that, else null.
    List<String>? parts(String pattern, String code) => RegExp(
      '^$pattern\$',
      dotAll: true,
    ).firstMatch(code)?.groups([1, 2]).map((g) => (g ?? '').trim()).toList();

    var options = code;
    if (parts(
          r"\\?extension_loaded\(\s*'pdo_mysql'\s*\)\s*\?(.*):\s*\[\s*\]()",
          options,
        )
        case [final inner, _]) {
      options = inner;
    }
    if (parts(r'\\?array_filter\((.*?),?\s*\)()', options) case [
      final inner,
      _,
    ]) {
      options = inner;
      final callback = parts(
        r'(.*\S)\s*,\s*fn\s*\(\$value\)\s*=>\s*\$value\s*!==\s*null()',
        options,
      );
      options = callback?.first ?? options;
      _dropsNull = callback != null;
      _dropsFalse = callback == null;
    }
    // Laravel 13: the check of the certificate, where PHP has it.
    final two = parts(
      r"(\[.*\])\s*\+\s*\(defined\(\\?(?:Pdo\\)?Mysql::class\s*\.\s*"
      r"'::ATTR_SSL_VERIFY_SERVER_CERT'\)\s*\?\s*(\[.*\])\s*:\s*\[\s*\]\s*\)",
      options,
    );
    final first = _array(two?.first ?? options, _attribute);
    final second = _array(two?.last ?? '[]', _attribute);
    return first == null || second == null ? null : {...second, ...first};
  }

  /// What follows `ATTR_` in the PDO option [code], which Laravel's own file
  /// writes in two ways at once for PHP 8.5; null for any other key.
  static String? _attribute(String code) {
    final both = RegExp(
      r'^\(\s*PHP_VERSION_ID\s*>=\s*80500\s*\?([^?:]+::\w+)\s*:([^?:]+::\w+)\s*\)$',
    ).firstMatch(code);
    if (both != null) {
      final name = _attribute(both[1]!.trim());
      return name == _attribute(both[2]!.trim()) ? name : null;
    }
    return RegExp(r'^(?:\\?PDO::(?:MYSQL_)?|\\?(?:Pdo\\)?Mysql::)ATTR_(\w+)$')
        .firstMatch(code)?[1];
  }

  /// The entries of [code] when it is one plain array whose keys [key]
  /// reads, else null.
  static Map<String, String>? _array(
    String code, [
    String? Function(String code) key = _string,
  ]) {
    if (!code.startsWith('[')) {
      return null;
    }
    final entries = <String, String>{};
    for (var at = 1; at < code.length; at++) {
      final item = _expression(code, at);
      at += item.length;
      if (item.trim().isNotEmpty) {
        final before = _expression(item, 0, arrow: true);
        final name = key(before.trim());
        if (name == null || before.length == item.length) {
          return null;
        }
        entries[name] = item.substring(before.length + 2).trim();
      }
      if (!code.startsWith(',', at)) {
        return code.substring(at) == ']' ? entries : null;
      }
    }
    return null;
  }

  /// The expression at [start]: up to the `,`, the `;` or the closing
  /// bracket that is not its own, and with [arrow] up to a `=>`.
  static String _expression(String code, int start, {bool arrow = false}) {
    var depth = 0;
    var i = start;
    while (i < code.length) {
      final c = code[i];
      if (c == "'" || c == '"') {
        i = _stringEnd(code, i);
        continue;
      }
      if ('[({'.contains(c)) {
        depth++;
      } else if (depth == 0 &&
          (',;])}'.contains(c) || (arrow && code.startsWith('=>', i)))) {
        break;
      } else if ('])}'.contains(c)) {
        depth--;
      }
      i++;
    }
    return code.substring(start, i);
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

  /// What the file [source] returns, when a `return` of its own says it
  /// (not one inside an `if`), else nothing.
  static String _returned(String source) {
    final code = _withoutComments(source);
    // No heredoc, and no `if (...): ... endif`.
    if (!code.startsWith('<?php') ||
        code.contains(RegExp(r'<<<|\bend(if|switch|for|foreach|while)\b'))) {
      return '';
    }
    for (var at = 5; at < code.length; at++) {
      final statement = _expression(code, at);
      at += statement.length;
      final returned = RegExp(
        r'^\s*return\b(.*)$',
        dotAll: true,
      ).firstMatch(statement);
      if (returned != null) {
        return code.startsWith(';', at) ? returned[1]!.trim() : '';
      }
      if (statement.contains(RegExp(r'\breturn\b'))) {
        return ''; // Another one before it, under a condition.
      }
    }
    return '';
  }

  /// [code] with its comments blanked out; strings are kept.
  static String _withoutComments(String code) => code.replaceAllMapped(
    RegExp(
      r"""'(?:[^'\\]|\\.)*'|"(?:[^"\\]|\\.)*"|/\*.*?\*/|(?://|#(?!\[))[^\n]*""",
      dotAll: true,
    ),
    (m) => m[0]!.startsWith(RegExp('[\'"]')) ? m[0]! : ' ',
  );
}

/// How a Laravel application's database connection uses TLS, as the settings
/// Daravel reads.
final class LaravelDatabaseTls {
  /// Reads it for [from], whose driver is [driver] (`pgsql`, `mysql` or
  /// `mariadb`) and whose `DB_URL` has the TLS parameters [query]. [own] is
  /// the `.env` of this project: a file it names stands in for one of
  /// Laravel that cannot be found.
  LaravelDatabaseTls(
    LaravelConnection from,
    String driver, {
    Map<String, String> query = const {},
    this._own = const {},
  }) {
    if (driver == 'pgsql') {
      _postgres(from, query);
    } else {
      _mysql(from, query);
    }
  }

  /// The settings of `.env` this describes; empty ones have no value there.
  static const Set<String> keys = {
    'DB_SSLMODE',
    'DB_SSLROOTCERT',
    'DB_SSLCERT',
    'DB_SSLKEY',
  };

  final Map<String, String> _own;

  /// `DB_SSLMODE` and the files that go with it; empty for no TLS.
  final Map<String, String> settings = {};

  /// Whether Laravel encrypts when the server can and goes on without when
  /// not (`prefer`, its default for PostgreSQL). Daravel has no such mode.
  bool prefers = false;

  /// Whether the mode is Laravel's. When it could not be read, [settings]
  /// holds `verify-full`, which is no weaker, and [warnings] says so.
  bool isKnown = true;

  /// What the settings do not say, and what to do about it.
  final List<(String, String)> warnings = [];

  /// The modes from the weakest to the strictest, by libpq's names and
  /// MySQL's.
  static int strictness(String? mode) => switch (_normal(mode)) {
    '' || 'disable' || 'disabled' => 0,
    'allow' || 'prefer' || 'preferred' => 1,
    final name when name.startsWith('verify') => 3,
    _ => 2,
  };

  static String _normal(String? mode) =>
      (mode ?? '').trim().toLowerCase().replaceAll('_', '-');

  /// [strictness] of what the settings [env] of a Daravel application ask of
  /// a [driver]: a CA alone means that the server is checked, and on MySQL
  /// and MariaDB so does one with any mode but `disable`.
  static int strictnessOf(Map<String, String> env, String driver) {
    final mode = strictness(env['DB_SSLMODE']);
    final hasCa = [
      'DB_SSLROOTCERT',
      if (driver != 'pgsql') 'MYSQL_ATTR_SSL_CA',
    ].any((key) => (env[key] ?? '').isNotEmpty);
    final unset = _normal(env['DB_SSLMODE']).isEmpty;
    return hasCa && (unset || (driver != 'pgsql' && mode > 0)) ? 3 : mode;
  }

  /// The value of the configuration, or what the `.env` says when that has
  /// none: Laravel does not use it then, but it says what was wanted.
  static LaravelValue _or(LaravelValue configured, LaravelValue inEnv) =>
      configured == _none ? inEnv : configured;

  void _unknownMode() {
    isKnown = false;
    settings['DB_SSLMODE'] = 'verify-full';
  }

  void _warnNotRead(String what, String key) => warnings.add((
    'config/database.php sets $what by PHP that adopt does not read',
    'Set $key in the .env of this project to what it comes to.',
  ));

  /// Takes the file [key] of this project's own `.env`; false without one.
  bool _useOwn(String key) {
    final file = _own[key] ?? '';
    if (file.isNotEmpty) {
      settings[key] = file;
    }
    return file.isNotEmpty;
  }

  void _file(
    LaravelConnection from,
    String key,
    String what,
    LaravelValue value,
  ) {
    if (!value.read) {
      _useOwn(key);
      _warnNotRead(what, key);
    }
    if (value.text case final path?) {
      final file = from.file(path);
      if (File(file).existsSync() ||
          !File(_own[key] ?? '').existsSync() ||
          !_useOwn(key)) {
        settings[key] = file;
        if (!File(file).existsSync()) {
          warnings.add((
            '$file is not on this machine',
            'The Laravel application reads it for TLS to the database. Put '
                'it there, or set $key to where it is.',
          ));
        }
      }
    }
  }

  void _mysql(LaravelConnection from, Map<String, String> query) {
    if (from.isRead && from._options == null) {
      _warnNotRead('the PDO options', 'DB_SSLMODE and DB_SSLROOTCERT');
    }
    if (from._options == null || !from.isRead) {
      _unknownMode();
      _useOwn('DB_SSLROOTCERT');
      return;
    }
    final ca = _or(
      from.attribute('SSL_CA'),
      _or(
        from.fromEnv('MYSQL_ATTR_SSL_CA'),
        _or((
          text: query['sslrootcert'],
          read: true,
        ), from.fromEnv('DB_SSLROOTCERT')),
      ),
    );
    final verify = from.attribute('SSL_VERIFY_SERVER_CERT');
    final directory = from.attribute('SSL_CAPATH');
    final certificate = _or(
      from.attribute('SSL_CERT'),
      from.attribute('SSL_KEY'),
    );
    // As PDO MySQL: with any of them there is TLS, and the server verified.
    final tls = [ca, directory, certificate, from.attribute('SSL_CIPHER')];
    var caIsOwn = false;
    if (!verify.read) {
      _warnNotRead('MYSQL_ATTR_SSL_VERIFY_SERVER_CERT', 'DB_SSLMODE');
    }
    if (ca.text != null && from.checksNothing) {
      settings['DB_SSLMODE'] = 'require';
      warnings.add((
        'Laravel does not check the certificate of the database server '
            '(MYSQL_ATTR_SSL_VERIFY_SERVER_CERT is false)',
        'The connection is encrypted here too, and checked as little '
            '(DB_SSLMODE=require). DB_SSLMODE=verify-full with '
            'DB_SSLROOTCERT=${from.file(ca.text!)} checks it.',
      ));
    } else if (tls.any((value) => value != _none)) {
      settings['DB_SSLMODE'] = 'verify-full';
      isKnown = tls.any((value) => value.text != null);
      caIsOwn = ca == _none && _useOwn('DB_SSLROOTCERT');
      _file(from, 'DB_SSLROOTCERT', 'MYSQL_ATTR_SSL_CA', ca);
    } else if (!from.url.read) {
      _unknownMode();
      _useOwn('DB_SSLROOTCERT');
    } else if (query['sslmode'] ?? from.fromEnv('DB_SSLMODE').text
        case final mode?) {
      settings['DB_SSLMODE'] = mode;
    }
    if (directory != _none && ca == _none && !caIsOwn) {
      warnings.add((
        'Laravel reads the CA of the database server from a directory '
            '(MYSQL_ATTR_SSL_CAPATH)',
        'Set DB_SSLROOTCERT to the file of the CA in the .env of this '
            'project.',
      ));
    }
    if (certificate != _none) {
      warnings.add((
        'Laravel shows the database server a client certificate '
            '(MYSQL_ATTR_SSL_CERT)',
        'Daravel has none on MySQL and MariaDB: a database user that must '
            'show one (REQUIRE X509) cannot log in.',
      ));
    }
  }

  static const Set<String> _postgresModes = {
    'disable',
    'allow',
    'prefer',
    'require',
    'verify-ca',
    'verify-full',
  };

  void _postgres(LaravelConnection from, Map<String, String> query) {
    LaravelValue value(String key, String env) => query[key] != null
        ? (text: query[key], read: true)
        : _or(from.option(key), from.fromEnv(env));
    void clientCertificate() {
      _file(from, 'DB_SSLCERT', 'sslcert', value('sslcert', 'DB_SSLCERT'));
      _file(from, 'DB_SSLKEY', 'sslkey', value('sslkey', 'DB_SSLKEY'));
    }

    if (!from.isRead) {
      keys.forEach(_useOwn);
      _unknownMode();
      return;
    }
    final ca = value('sslrootcert', 'DB_SSLROOTCERT');
    // A DB_SSLMODE that config/database.php does not read (up to Laravel 12
    // it holds 'prefer') still says what was wanted.
    final configured = from.option('sslmode');
    final inEnv = from.fromEnv('DB_SSLMODE').text;
    final mode =
        query['sslmode'] ??
        (strictness(inEnv) > strictness(configured.text)
            ? inEnv
            : configured.text ?? inEnv) ??
        'prefer';
    if (query['sslmode'] == null && !(configured.read && from.url.read)) {
      _unknownMode();
      if (!configured.read) {
        _warnNotRead('sslmode', 'DB_SSLMODE');
      }
    } else if (!_postgresModes.contains(_normal(mode))) {
      _unknownMode();
      _warnNotRead('sslmode ("$mode")', 'DB_SSLMODE');
    } else {
      switch (strictness(mode)) {
        case 0:
          settings['DB_SSLMODE'] = 'disable';
          return;
        case 1:
          prefers = true;
          clientCertificate();
          return;
        case 2 when ca == _none:
          settings['DB_SSLMODE'] = 'require';
          clientCertificate();
          return;
      }
      settings['DB_SSLMODE'] = 'verify-full';
      // libpq checks the chain for `require` with a CA and for `verify-ca`;
      // Daravel checks the host name with it.
      if (_normal(mode) != 'verify-full') {
        warnings.add((
          'Laravel checks the certificate of the database server, but not '
              'its host name (sslmode $mode)',
          'Daravel checks both (DB_SSLMODE=verify-full): DB_HOST must be a '
              'name the certificate has.',
        ));
      }
      if (ca == _none && !_useOwn('DB_SSLROOTCERT')) {
        warnings.add((
          'Laravel checks the certificate of the database server without '
              'naming a CA',
          'libpq then reads ~/.postgresql/root.crt, and Daravel the CAs of '
              'the machine: set DB_SSLROOTCERT when the CA is another.',
        ));
      }
    }
    // `system`: the CAs of the machine, which are Daravel's default.
    if (ca.text != 'system') {
      _file(from, 'DB_SSLROOTCERT', 'sslrootcert', ca);
    }
    clientCertificate();
  }
}

/// The settings that stand for the parameters of a `DB_URL` that decide
/// whom the connection trusts.
const Map<String, String> _trustParameters = {
  'sslmode': 'DB_SSLMODE',
  'sslrootcert': 'DB_SSLROOTCERT',
  'sslcert': 'DB_SSLCERT',
  'sslkey': 'DB_SSLKEY',
  'server_public_key': 'DB_MYSQL_SERVER_PUBLIC_KEY',
  'public_key_retrieval': 'DB_MYSQL_PUBLIC_KEY_RETRIEVAL',
};

/// [url] without the parameters that decide whom the connection trusts:
/// those of [tls], and the settings the [others] stand for. A URL that
/// cannot be decoded stays as it is: whoever connects with it says what is
/// wrong.
({String url, Map<String, String> tls, Map<String, String> others})
splitTrustOfUrl(String url) {
  final tls = <String, String>{};
  final others = <String, String>{};
  try {
    for (final MapEntry(:key, :value) in Uri.parse(
      url,
    ).queryParameters.entries) {
      if (value.isNotEmpty) {
        switch (_trustParameters[key]) {
          case final setting? when LaravelDatabaseTls.keys.contains(setting):
            tls[key] = value;
          case final setting?:
            others[setting] = value;
        }
      }
    }
  } on Object {
    return (url: url, tls: const {}, others: const {});
  }
  if (tls.isEmpty && others.isEmpty) {
    return (url: url, tls: tls, others: others);
  }
  // The text itself, so what stays is not encoded another way.
  final mark = url.indexOf('?');
  final kept = url
      .substring(mark + 1)
      .split('&')
      .where((part) => !_trustParameters.containsKey(part.split('=').first));
  return (
    url: url.substring(0, mark) + (kept.isEmpty ? '' : '?${kept.join('&')}'),
    tls: tls,
    others: others,
  );
}

/// The settings the parameters [tls] of a `DB_URL` stand for.
Map<String, String> settingsOfTls(Map<String, String> tls) => {
  for (final MapEntry(:key, :value) in tls.entries)
    _trustParameters[key]!: value,
};

/// The driver of a `DB_URL`, when it is one of a server Daravel supports.
String? serverOfUrl(String url) => switch (ConnectionConfig.driverOfUrl(url)) {
  final driver? when const {'pgsql', 'mysql', 'mariadb'}.contains(driver) =>
    driver,
  _ => null,
};
