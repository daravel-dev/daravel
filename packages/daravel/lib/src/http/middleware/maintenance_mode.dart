import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart';

import '../../foundation/clock.dart';
import '../../foundation/container.dart';
import '../../foundation/detached.dart';
import '../../foundation/glob.dart';
import '../../foundation/maintenance_mode.dart';
import '../../foundation/slashes.dart';
import '../../foundation/untrusted_json.dart';
import '../../logging/logger.dart';
import '../headers.dart';
import '../http_exceptions.dart';
import '../maintenance_answers.dart';
import '../middleware.dart';
import '../middleware_chain.dart';
import '../request.dart';
import '../response.dart';
import '../serve_clock.dart';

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
/// waited for, up to [readTimeout]. When the store cannot be read, or does
/// not answer in that time, the state read last is
/// kept, so an outage neither brings a site that is down back up nor takes
/// a site that is up down. Before any read has succeeded, the application
/// answers as down (503, with only the health routes and [except] open:
/// the payload's `except` and secret are not known yet), so a server that
/// starts during an outage fails closed. The first failure is logged as an
/// error, and the read that succeeds after it as a notice. Laravel's
/// middleware reads the store on every request and lets the error fail
/// that request. The `down` file is read in place, as before: it is always
/// known, and an error reading it fails the request, unless it is one for a
/// health route or an [except] path.
final class PreventRequestsDuringMaintenance implements MiddlewareStep {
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
    this.readTimeout = const Duration(seconds: 5),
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

  /// How long one read of a [driver] that is no file may take. A longer one
  /// is a read that failed: a store that never answers would otherwise keep
  /// every request waiting for the first read, and the state for ever after.
  final Duration readTimeout;

  /// The bypass cookie's name.
  static const String cookieName = 'daravel_maintenance';

  /// By [ServeClock]; null before the first.
  int? _checkedAt;
  Map<String, Object?>? _state;
  Future<void>? _reading;
  bool _known = false;
  bool _attempted = false;
  bool _failing = false;

  /// The state answered with before any read succeeded: down, defaults.
  static const Map<String, Object?> _unknown = <String, Object?>{};

  bool get _due => switch (_checkedAt) {
    null => true,
    final at => ServeClock.read() - at >= checkInterval.inMicroseconds,
  };

  void _checked() => _checkedAt = ServeClock.read();

  /// Reads [driver] once and keeps what it read. It never fails: a driver
  /// that fails keeps the state read last, and a logger that fails is
  /// ignored.
  Future<void> _read() async {
    try {
      final state = await driver.read().timeout(readTimeout);
      _state = state;
      _known = true;
      if (_failing) {
        _failing = false;
        _log(
          (logger) => logger.notice(
            'Maintenance mode: the ${driver.runtimeType} can be read again; '
            'the application is ${state == null ? 'up' : 'down'}.',
          ),
        );
      }
    } on Object catch (error, stack) {
      if (!_failing) {
        _failing = true;
        _log(
          (logger) => logger.error(
            'Maintenance mode: the ${driver.runtimeType} could not be read; '
            'the application ${switch ((_known, _state)) {
              (false, _) => 'answers as down until it can be read',
              (true, null) => 'stays up until it can be read',
              (true, _) => 'stays down until it can be read',
            }}.',
            error: error,
            stackTrace: stack,
          ),
        );
      }
    } finally {
      _attempted = true;
      _checked();
    }
  }

  /// Writes to the application's logger, if there is one; a logger that
  /// fails is ignored, so that [_read] never fails.
  static void _log(void Function(Logger logger) write) {
    try {
      final logger = Container.currentOrNull?.tryMake<Logger>();
      if (logger != null) {
        write(logger);
      }
    } on Object {
      // Nowhere to report it: the state is kept as it is.
    }
  }

  @override
  Future<Response> handle(Request request, Next next) =>
      runStep(this, request, next);

  @internal
  @override
  Response after(Request request, Response response) => response;

  @internal
  @override
  FutureOr<Response?> before(Request request) {
    final file = _file;
    if (file != null) {
      if (_due) {
        try {
          _state = file.read();
        } on FileSystemException {
          if (_except.contains(request.path)) {
            return null;
          }
          rethrow;
        }
        _checked();
      }
      return _answer(_state, request);
    }
    return _beforeOfDriver(request);
  }

  /// [before] of a [driver] that is no file.
  FutureOr<Response?> _beforeOfDriver(Request request) {
    if (_due) {
      // One read shared by every request: detached, so it runs with the
      // application's container and nothing of the request that starts it
      // (its scope, its transaction, its query capture). Cleared by a
      // callback, which runs after the assignment even when the read fails
      // at once.
      _reading ??= runDetachedAsync(
        () => _read().whenComplete(() => _reading = null),
        name: 'maintenance mode read',
      ).value;
    }
    final reading = _reading;
    if (!_attempted && reading != null) {
      return reading.then((_) => _answer(_current, request));
    }
    return _answer(_current, request);
  }

  Map<String, Object?>? get _current => _known ? _state : _unknown;

  /// The answer while the application is down as [state] says; null when
  /// [request] may go on. The 503 is thrown.
  Response? _answer(Map<String, Object?>? state, Request request) {
    if (state == null || _except.contains(request.path)) {
      return null;
    }
    if (_excepted(state['except'], request.path)) {
      return null;
    }
    final secret = state['secret'];
    if (secret is String && secret.isNotEmpty) {
      if (request.path == '/$secret') {
        return Response.redirect('/')
            .withHeader('set-cookie', bypassCookie(secret));
      }
      if (hasValidBypassCookie(request, secret)) {
        return null;
      }
    }
    final retry = retryAfter(state['retry']);
    final refresh = refreshAfter(state['refresh']);
    final answer = HttpException(
      state['status'] is int ? state['status']! as int : 503,
      'Service Unavailable',
      headers: <String, String>{'retry-after': ?retry, 'refresh': ?refresh},
    );
    // Down because the state cannot be read is a failure, not an answer.
    throw !_known && identical(state, _unknown)
        ? answer
        : maintenanceAnswer(answer);
  }

  /// Whether [path] is in the payload's [except], as Laravel's maintenance
  /// stub decides: both without the slashes around them (`/` stays `/`),
  /// the path percent-decoded, and equal or matching with `*` as any text.
  static bool _excepted(Object? except, String path) {
    if (except is! List) {
      return false;
    }
    String trim(String value) => value == '/' ? value : trimSlashes(value);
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
      final payload = decodeUntrustedJson(base64.decode(raw));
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
