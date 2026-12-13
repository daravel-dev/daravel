import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../cache/cache.dart';
import '../../foundation/clock.dart';
import '../../foundation/container.dart';
import '../../foundation/glob.dart';
import '../../logging/logger.dart';
import '../headers.dart';
import '../http_exceptions.dart';
import '../middleware.dart';
import '../request.dart';
import '../response.dart';

/// Maintenance mode state in `storage/framework/down`, the file and JSON
/// shape Laravel's `php artisan down` writes (`dartisan down` / `up`).
final class MaintenanceMode {
  /// The maintenance state in the file [path].
  MaintenanceMode(this.path);

  /// The `down` file of the application at [basePath].
  factory MaintenanceMode.at(String basePath) =>
      MaintenanceMode(p.join(basePath, 'storage', 'framework', 'down'));

  /// The `down` file.
  final String path;

  /// Whether the application is down.
  bool get active => File(path).existsSync();

  /// The stored options, or `null` when the application is up.
  Map<String, Object?>? read() {
    try {
      final decoded = jsonDecode(File(path).readAsStringSync());
      return decoded is Map<String, Object?> ? decoded : <String, Object?>{};
    } on PathNotFoundException {
      return null;
    } on FormatException {
      return <String, Object?>{};
    }
  }

  /// Takes the application down: [secret] lets visitors through with a
  /// cookie, [retry] sets `Retry-After`, [refresh] the `Refresh` header,
  /// [except] lists paths that stay up.
  void activate({
    String? secret,
    int? retry,
    int? refresh,
    int status = 503,
    List<String> except = const <String>[],
  }) => _write(
    MaintenanceModeDriver.payload(
      secret: secret,
      retry: retry,
      refresh: refresh,
      status: status,
      except: except,
    ),
  );

  void _write(Map<String, Object?> payload) => File(path)
    ..parent.createSync(recursive: true)
    ..writeAsStringSync(jsonEncode(payload));

  /// Returns whether the application was down.
  bool deactivate() {
    final file = File(path);
    if (!file.existsSync()) {
      return false;
    }
    file.deleteSync();
    return true;
  }
}

/// Where maintenance mode is kept: Laravel's
/// `Illuminate\Contracts\Foundation\MaintenanceMode`. The application's
/// driver is `Application.maintenanceMode`, chosen by
/// `APP_MAINTENANCE_DRIVER`: [FileBasedMaintenanceMode] (`file`, the
/// default) or [CacheBasedMaintenanceMode] (`cache`).
abstract interface class MaintenanceModeDriver {
  /// Whether the application is down.
  Future<bool> active();

  /// The payload the application was taken down with, or `null` when it is
  /// up. A stored value that is not a map reads as an empty map: down, with
  /// the defaults.
  Future<Map<String, Object?>?> read();

  /// Takes the application down with [payload] (see [payload]).
  Future<void> activate(Map<String, Object?> payload);

  /// Brings the application up; returns whether it was down.
  Future<bool> deactivate();

  /// The payload Laravel's `php artisan down` stores, with the keys in its
  /// order: [secret] lets visitors through with a cookie, [retry] sets
  /// `Retry-After`, [refresh] the `Refresh` header, [status] the status of
  /// the answer, and [except] lists paths that stay up. `redirect` and
  /// `template` are always `null`.
  static Map<String, Object?> payload({
    String? secret,
    int? retry,
    int? refresh,
    int status = 503,
    List<String> except = const <String>[],
  }) => <String, Object?>{
    'except': except,
    'redirect': null,
    'retry': retry,
    'refresh': refresh,
    'secret': secret,
    'status': status,
    'template': null,
  };
}

/// Maintenance mode in the `down` file of one machine
/// (`APP_MAINTENANCE_DRIVER=file`, the default): Laravel's
/// `FileBasedMaintenanceMode`.
final class FileBasedMaintenanceMode implements MaintenanceModeDriver {
  /// Maintenance mode in [file].
  FileBasedMaintenanceMode(this.file);

  /// The `down` file of the application at [basePath].
  factory FileBasedMaintenanceMode.at(String basePath) =>
      FileBasedMaintenanceMode(MaintenanceMode.at(basePath));

  /// The `down` file.
  final MaintenanceMode file;

  @override
  Future<bool> active() async => file.active;

  @override
  Future<Map<String, Object?>?> read() async => file.read();

  @override
  Future<void> activate(Map<String, Object?> payload) async =>
      file._write(payload);

  @override
  Future<bool> deactivate() async => file.deactivate();
}

/// Maintenance mode in a cache store that several machines share
/// (`APP_MAINTENANCE_DRIVER=cache`, the store in `APP_MAINTENANCE_STORE`):
/// Laravel's `CacheBasedMaintenanceMode`.
///
/// The payload is stored without expiry under [key], Laravel's
/// `illuminate:foundation:down` by default, after the store's prefix
/// (`CACHE_PREFIX`), where Laravel's stores put their own prefix: a Laravel
/// application whose `cache.prefix` is the same, on a store both can read
/// (Redis with `REDIS_SERIALIZER=php`), sees one maintenance state.
final class CacheBasedMaintenanceMode implements MaintenanceModeDriver {
  /// Maintenance mode under [key] in [store].
  CacheBasedMaintenanceMode(this.store, {this.key = laravelKey});

  /// The key Laravel's `MaintenanceModeManager` uses.
  static const String laravelKey = 'illuminate:foundation:down';

  /// The store the payload is kept in.
  final CacheRepository store;

  /// The key of the payload, before the store's prefix.
  final String key;

  @override
  Future<bool> active() => store.has(key);

  @override
  Future<Map<String, Object?>?> read() async =>
      switch (await store.get<Object?>(key)) {
        null => null,
        final Map<Object?, Object?> map => <String, Object?>{
          for (final MapEntry(:key, :value) in map.entries) '$key': value,
        },
        final String text => _decode(text),
        _ => <String, Object?>{},
      };

  /// Laravel's down file, stored as text.
  static Map<String, Object?> _decode(String text) {
    try {
      final decoded = jsonDecode(text);
      return decoded is Map<String, Object?> ? decoded : <String, Object?>{};
    } on FormatException {
      return <String, Object?>{};
    }
  }

  @override
  Future<void> activate(Map<String, Object?> payload) =>
      store.forever(key, payload);

  @override
  Future<bool> deactivate() async {
    if (!await active()) {
      return false;
    }
    await store.forget(key);
    return true;
  }
}

/// Answers 503 while the application is in maintenance mode, like Laravel's
/// `PreventRequestsDuringMaintenance`.
///
/// Health routes and [except] paths stay available, and so do the paths of
/// the payload's `except`, matched as Laravel's maintenance stub matches
/// them: without the slashes around them, `*` standing for any text.
/// Visiting `/<secret>` sets a `daravel_maintenance` bypass cookie (an HMAC
/// of its expiry with the secret, valid for 12 hours, as Laravel's) and
/// redirects to `/`. The maintenance state is read at most once every
/// [checkInterval] (a second), so requests stay cheap: a `down` on another
/// machine is noticed within it.
///
/// A [driver] other than the `down` file (a cache store) is read in the
/// background once its state is known: requests are answered from the
/// state read last and never wait for the store. Only the first read is
/// waited for. When the store cannot be read, the state read last is
/// kept, so an outage neither brings a site that is down back up nor takes
/// a site that is up down. Before any read has succeeded, the application
/// answers as down (503, with only the health routes and [except] open:
/// the payload's `except` and secret are not known yet), so a server that
/// starts during an outage fails closed. The first failure is logged as an
/// error, and the read that succeeds after it as a notice. Laravel's
/// middleware reads the store on every request and lets the error fail
/// that request. The `down` file is read in place, as before: it is always
/// known, and an error reading it fails the request.
final class PreventRequestsDuringMaintenance implements Middleware {
  /// Answers 503 while the `down` file [mode] exists.
  PreventRequestsDuringMaintenance(
    MaintenanceMode mode, {
    Set<String> except = const <String>{},
    Duration checkInterval = const Duration(seconds: 1),
  }) : this.using(
         FileBasedMaintenanceMode(mode),
         except: except,
         checkInterval: checkInterval,
       );

  /// Answers 503 while [driver] is active.
  PreventRequestsDuringMaintenance.using(
    this.driver, {
    this._except = const <String>{},
    this.checkInterval = const Duration(seconds: 1),
  }) : _file = switch (driver) {
         FileBasedMaintenanceMode(:final file) => file,
         _ => null,
       };

  /// Where the maintenance state is read.
  final MaintenanceModeDriver driver;

  final MaintenanceMode? _file;

  /// The `down` file checked; a [StateError] when [driver] is not a
  /// [FileBasedMaintenanceMode].
  MaintenanceMode get mode =>
      _file ??
      (throw StateError(
        'This middleware reads a ${driver.runtimeType}, not a down file: '
        'use driver.',
      ));

  final Set<String> _except;

  /// How often the maintenance state is read.
  final Duration checkInterval;

  /// The bypass cookie's name.
  static const String cookieName = 'daravel_maintenance';

  final Stopwatch _sinceCheck = Stopwatch();
  Map<String, Object?>? _state;
  Future<void>? _reading;
  bool _known = false;
  bool _attempted = false;
  bool _failing = false;

  /// The state answered with before any read succeeded: down, defaults.
  static const Map<String, Object?> _unknown = <String, Object?>{};

  bool get _due =>
      !_sinceCheck.isRunning || _sinceCheck.elapsed >= checkInterval;

  void _checked() => _sinceCheck
    ..reset()
    ..start();

  Future<void> _read() async {
    try {
      final state = await driver.read();
      _state = state;
      _known = true;
      if (_failing) {
        _failing = false;
        _logger()?.notice(
          'Maintenance mode: the ${driver.runtimeType} can be read again; '
          'the application is ${state == null ? 'up' : 'down'}.',
        );
      }
    } on Object catch (error, stack) {
      if (!_failing) {
        _failing = true;
        _logger()?.error(
          'Maintenance mode: the ${driver.runtimeType} could not be read; '
          'the application ${switch ((_known, _state)) {
            (false, _) => 'answers as down until it can be read',
            (true, null) => 'stays up until it can be read',
            (true, _) => 'stays down until it can be read',
          }}.',
          error: error,
          stackTrace: stack,
        );
      }
    } finally {
      _attempted = true;
      _checked();
    }
  }

  static Logger? _logger() => Container.currentOrNull?.tryMake<Logger>();

  @override
  Future<Response> handle(Request request, Next next) {
    final file = _file;
    if (file != null) {
      if (_due) {
        _state = file.read();
        _checked();
      }
      return _answer(_state, request, next);
    }
    if (_due) {
      // Cleared by a callback, which runs after the assignment even when
      // the read fails at once.
      _reading ??= _read().whenComplete(() => _reading = null);
    }
    final reading = _reading;
    if (!_attempted && reading != null) {
      return reading.then((_) => _answer(_current, request, next));
    }
    return _answer(_current, request, next);
  }

  Map<String, Object?>? get _current => _known ? _state : _unknown;

  Future<Response> _answer(
    Map<String, Object?>? state,
    Request request,
    Next next,
  ) {
    if (state == null || _except.contains(request.path)) {
      return next(request);
    }
    if (_excepted(state['except'], request.path)) {
      return next(request);
    }
    final secret = state['secret'];
    if (secret is String && secret.isNotEmpty) {
      if (request.path == '/$secret') {
        return Future.value(
          Response.redirect('/').withHeader('set-cookie', bypassCookie(secret)),
        );
      }
      if (hasValidBypassCookie(request, secret)) {
        return next(request);
      }
    }
    final retry = retryAfter(state['retry']);
    final refresh = refreshAfter(state['refresh']);
    return Future.error(
      HttpException(
        state['status'] is int ? state['status']! as int : 503,
        'Service Unavailable',
        headers: <String, String>{'retry-after': ?retry, 'refresh': ?refresh},
      ),
    );
  }

  /// Whether [path] is in the payload's [except], as Laravel's maintenance
  /// stub decides: both without the slashes around them (`/` stays `/`),
  /// the path percent-decoded, and equal or matching with `*` as any text.
  static bool _excepted(Object? except, String path) {
    if (except is! List) {
      return false;
    }
    String trim(String value) =>
        value == '/' ? value : value.replaceAll(RegExp(r'^/+|/+$'), '');
    var uri = trim(path);
    try {
      uri = Uri.decodeComponent(uri);
    } on ArgumentError {
      // Laravel's rawurldecode keeps a malformed sequence as it is.
    } on FormatException {
      // As above.
    }
    for (final entry in except) {
      if (entry is String && globMatches(trim(entry), uri)) {
        return true;
      }
    }
    return false;
  }

  static final RegExp _digits = RegExp(r'^[0-9]+$');

  /// The `Retry-After` value of a payload's `retry`, or null: a whole
  /// number, digits as text, or an HTTP date as text (Laravel's `down
  /// --retry` writes a number or an RFC 7231 date). Any other value, a text
  /// with a line break among them, gives no header.
  static String? retryAfter(Object? retry) => switch (retry) {
    final int seconds => '$seconds',
    final String text when _digits.hasMatch(text) => text,
    final String text when _isHttpDate(text) => text,
    _ => null,
  };

  /// The `Refresh` value of a payload's `refresh`, or null: a whole number
  /// or digits as text (Laravel's `down --refresh=15` stores `"15"`).
  static String? refreshAfter(Object? refresh) => switch (refresh) {
    final int seconds => '$seconds',
    final String text when _digits.hasMatch(text) => text,
    _ => null,
  };

  static bool _isHttpDate(String text) {
    if (text.contains(RegExp(r'[\x00-\x1f\x7f]'))) {
      return false;
    }
    try {
      HttpDate.parse(text);
      return true;
    } on Exception {
      // dart:io's HttpException, or a FormatException.
      return false;
    }
  }

  /// A `Set-Cookie` value granting access for 12 hours.
  static String bypassCookie(String secret) {
    final expires = Clock.now().toUtc().add(const Duration(hours: 12));
    final timestamp = expires.millisecondsSinceEpoch ~/ 1000;
    final value = base64.encode(
      utf8.encode(
        jsonEncode(<String, Object?>{
          'expires_at': timestamp,
          'mac': _mac(timestamp, secret),
        }),
      ),
    );
    return '$cookieName=$value; Expires=${HttpDate.format(expires)}; '
        'Path=/; HttpOnly; SameSite=Lax';
  }

  /// Whether [request] carries a bypass cookie made with [secret] that has
  /// not expired.
  ///
  /// The first cookie of that name that decodes is the one checked: a
  /// later one is looked at only when an earlier one does not decode, so a
  /// first cookie that decodes but is expired or wrongly signed ends the
  /// search.
  static bool hasValidBypassCookie(Request request, String secret) {
    final raw = _cookie(request.headers, cookieName);
    if (raw == null) {
      return false;
    }
    try {
      final payload = jsonDecode(utf8.decode(base64.decode(raw)));
      if (payload is! Map<String, Object?>) {
        return false;
      }
      final expiresAt = payload['expires_at'];
      final mac = payload['mac'];
      if (expiresAt is! int || mac is! String) {
        return false;
      }
      return _equals(_mac(expiresAt, secret), mac) &&
          expiresAt >= Clock.now().millisecondsSinceEpoch ~/ 1000;
    } on FormatException {
      return false;
    }
  }

  static String _mac(int timestamp, String secret) => Hmac(
    sha256,
    utf8.encode(secret),
  ).convert(utf8.encode('$timestamp')).toString();

  static bool _equals(String a, String b) {
    if (a.length != b.length) {
      return false;
    }
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  static String? _cookie(Headers headers, String name) {
    for (final line in headers.all('cookie')) {
      for (final part in line.split(';')) {
        final separator = part.indexOf('=');
        if (separator > 0 && part.substring(0, separator).trim() == name) {
          try {
            return Uri.decodeComponent(part.substring(separator + 1).trim());
          } on ArgumentError {
            continue;
          } on FormatException {
            continue;
          }
        }
      }
    }
    return null;
  }
}
