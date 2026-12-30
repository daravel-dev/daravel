import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:daravel/daravel.dart';

import 'config.dart';
import 'handlers.dart';
import 'manager.dart';
import 'session.dart';

/// Starts the session for a request and saves it after the response
/// (Laravel's `StartSession`): the id comes from the session cookie
/// (decrypted by [EncryptCookiesMiddleware] when that runs first), the
/// attributes from the handler; the response gets the cookie back, the
/// previous URL is recorded for `GET` page requests, and 2 requests in 100
/// sweep expired sessions after the response is made: in the request for a
/// one-query sweep, detached from it for a handler that [SweepsInRounds]
/// (the `file` driver).
///
/// A request has one session, as a Laravel request has one session store:
/// when one of these already started it (the `web` group around a route
/// that names its own, directly or under another alias), another only
/// calls the next layer. It loads, saves and sets nothing, so its own
/// [lottery] does not apply; the session that runs is the outer one's.
///
/// [ReadOnlySessionMiddleware] (the `session.read` alias), for a route
/// that polls, loads the session, with its guard, and nothing is written back: no
/// save, no flash ageing, no cookie (the session's, `XSRF-TOKEN` or a
/// queued one), no previous URL and no garbage collection, so a slow poll
/// cannot undo a logout or a flash that a form made meanwhile (#566). A
/// route inside the `web` group that names `session.read` gets it: the
/// group's session middleware sees it among the route's and reads only.
/// So does a session started before routing (a global middleware): it
/// decides again once the route is known, after the response, and saves
/// and sets nothing for a route that names `session.read`, also when the
/// response came before that middleware ran (a `429` of a throttle named
/// first, a refused body). A session middleware nested inside it (the
/// `web` group's) makes it read-only as soon as it runs, so that the CSRF
/// middleware after it sets no `XSRF-TOKEN` cookie either.
/// While the store of the sessions cannot be read (the `redis` and `cache`
/// drivers), the session is [Session.isUnavailable]: a request that reads
/// or changes it gets 503, one that never does is served, and neither
/// writes anything or sets a cookie, so the stored session and the
/// browser's cookies are as they were once the store is back. A login makes a
/// new session all the same, and a remember cookie says who the user is.
///
/// When the store is lost between the read and the save, the route has run.
/// A request that changed its session gets 503 all the same, without a
/// cookie: the change is lost, and an answer that says "logged in" would be
/// wrong. One that did not has its answer, for nothing of it is lost.
///
/// A session that ended while a slow request ran (a logout, or a login, in
/// another request) stays ended: that request's session is not saved, and
/// its response sets neither the session's cookie nor `XSRF-TOKEN`
/// ([Session.isGone]). An id the store does not know is never taken from the
/// cookie: the visitor gets a session with a new one.
///
/// A change to a read-only session stays in the request; in debug mode
/// (`APP_DEBUG`) it throws a [StateError], so a route is not marked
/// read-only by mistake, and otherwise the first one is logged as a
/// warning.
final class StartSessionMiddleware implements PrioritizedMiddleware {
  @override
  MiddlewarePriority get priority => MiddlewarePriority.startSession;

  /// Starts the session of each request and saves it after the response.
  const StartSessionMiddleware({this.lottery}) : readOnly = false;

  const StartSessionMiddleware._readOnly() : lottery = null, readOnly = true;

  /// The random source of the garbage-collection lottery (tests).
  final Random? lottery;

  /// Whether the session is loaded and never written back (a
  /// [ReadOnlySessionMiddleware]).
  final bool readOnly;

  /// Whether [request]'s route reads its session only: this one is
  /// [readOnly], or the route names one that is (`session.read` inside
  /// the `web` group, whose session middleware runs first).
  bool _readsOnly(Request request) =>
      readOnly ||
      (request.route?.resolvedMiddleware.any(
            (m) => m is StartSessionMiddleware && m.readOnly,
          ) ??
          false);

  @override
  Future<Response> handle(Request request, Next next) async {
    final started = request.sessionOrNull;
    if (started != null) {
      // Started by an outer one, which saves it and sets its cookie unless
      // the route reads only: the outer one ran before routing.
      if (!started.isReadOnly && _readsOnly(request)) {
        started.makeReadOnly(onWrite: (change) => _onWrite(request, change));
      }
      return next(request);
    }
    final manager = App.make<SessionManager>();
    final config = manager.config;
    final session = manager.session(request.cookie(config.cookie));
    ServiceUnavailableHttpException? unread;
    try {
      await session.start();
    } on ServiceUnavailableHttpException catch (error) {
      unread = error;
    }
    // `TestClient.withSession`: put there in process, never by a client.
    final seed = request.attributes.remove(SessionStore.seedAttribute);
    if (seed is Map<String, Object?> && unread == null) {
      seed.forEach(session.put);
    }
    request.attributes[RequestSession.sessionAttribute] = session;
    Container.current.currentScope?.put<Session>(session);
    // A guard asked before there was a session (by a global middleware)
    // knew of no user. It is asked again; a user it has stays.
    final auth = AuthScope.state();
    auth.resolved.removeWhere((guard) => auth.users[guard] == null);
    if (_readsOnly(request)) {
      session.makeReadOnly(onWrite: (change) => _onWrite(request, change));
    }

    final response = await next(request);
    // Unless a login made a new one, there is nothing to save.
    if (unread != null && session.isUnavailable) {
      if (response.status < 500) {
        // One that touched the session is in the log as a 503 already.
        _served(
          request,
          'without its session, which could not be read',
          unread,
        );
      }
      return response;
    }
    // Started before routing (a global middleware), this one did not know
    // the route. It is bound now, also when the response came before the
    // route's `session.read` ran.
    if (session.isReadOnly || _readsOnly(request)) {
      if (!session.isReadOnly) {
        session.makeReadOnly(onWrite: (change) => _onWrite(request, change));
      }
      return response;
    }
    await _collectGarbage(manager, config);

    final visited =
        request.method == 'GET' &&
        request.route != null &&
        !_isAjax(request) &&
        !_isPrefetch(request);
    if (visited) {
      session.previousUrl = request.fullUrl;
    }
    try {
      await session.save(request: request);
    } on ServiceUnavailableHttpException catch (error) {
      if (session.lostChanges(visited: visited)) {
        // A login, a cart, a flashed message is gone: the answer the route
        // made says otherwise.
        _hasRun(request);
        rethrow;
      }
      _served(
        request,
        'without renewing its session, which could not be saved',
        error,
      );
    } on QueryException {
      _hasRun(request);
      rethrow;
    }
    // The session ended while this request ran: its cookies are of no use,
    // and would put out those of the request that ended it. The CSRF
    // middleware could not know.
    var result = session.isGone ? _withoutXsrfCookie(response) : response;
    for (final MapEntry(key: name, value: (value, maxAge))
        in session.queuedCookies.entries) {
      // It would log in again whom a logout has just logged out.
      if (session.isGone && value != null && _remember.hasMatch(name)) {
        continue;
      }
      result = value == null
          ? result.withoutCookie(name, path: config.path, domain: config.domain)
          : result.withCookie(
              name,
              value,
              maxAge: maxAge,
              path: config.path,
              domain: config.domain,
              secure: config.secure,
              httpOnly: config.httpOnly,
              sameSite: config.sameSite,
              partitioned: config.partitioned,
            );
    }
    if (session.isGone) {
      return result;
    }
    return result.withCookie(
      config.cookie,
      session.id,
      maxAge: config.expireOnClose ? null : config.lifetime,
      path: config.path,
      domain: config.domain,
      secure: config.secure,
      httpOnly: config.httpOnly,
      sameSite: config.sameSite,
      partitioned: config.partitioned,
    );
  }

  /// The remember cookie of a session guard.
  static final RegExp _remember = RegExp(r'^remember_.+_[0-9a-f]{40}$');

  static Response _withoutXsrfCookie(Response response) {
    final lines = response.headers.all('set-cookie');
    final kept = [
      for (final line in lines)
        if (!line.startsWith('XSRF-TOKEN=')) line,
    ];
    return kept.length == lines.length
        ? response
        : response.withHeaderList('set-cookie', kept);
  }

  /// The route of [request] has run, and what it wrote is saved: a `503`
  /// would have the client send the request again.
  static void _hasRun(Request request) {
    if (!const {'GET', 'HEAD', 'OPTIONS'}.contains(request.method)) {
      request.attributes[ExceptionHandler.hasRunAttribute] = true;
    }
  }

  static void _served(Request request, String how, Object error) =>
      Log.logger.warning(
        'Served ${request.methodText} ${request.route?.path ?? '(no route)'} '
        '$how',
        <String, Object?>{'error': redactUrlInText('$error')},
      );

  /// Sweeps for a request that wins the lottery: a handler that
  /// [SweepsInRounds] detached ([SessionGarbageCollector]), any other in
  /// the request, so its query stays in the transaction of a refreshDatabase
  /// test. One that fails does not fail the request; in a transaction of the
  /// application, where PostgreSQL would refuse all that comes after it, the
  /// session and the commit, there is none.
  Future<void> _collectGarbage(
    SessionManager manager,
    SessionConfig config,
  ) async {
    final (hits, outOf) = config.lottery;
    final random = lottery ?? _shared;
    if (random.nextInt(outOf) + 1 > hits) {
      return;
    }
    final handler = manager.handler;
    final database = App.tryMake<DatabaseManager>();
    if (handler is SweepsInRounds) {
      // Never fails: a sweep's error goes to the application's logger.
      unawaited(manager.garbageCollector.trigger());
    } else if (database == null ||
        database.applicationTransactionLevel(connection: config.connection) ==
            0) {
      try {
        await handler.gc(config.lifetime);
      } on Exception catch (error) {
        // The route has run, and its session is still to be saved. The next
        // sweep takes the rows.
        Log.logger.warning(
          'Could not sweep the expired sessions',
          <String, Object?>{'error': redactUrlInText('$error')},
        );
      }
    }
  }

  static final Random _shared = Random();

  /// A change to the read-only session of [request]: an error in debug
  /// mode, a warning otherwise.
  static void _onWrite(Request request, String change) {
    final route =
        '${request.methodText} ${request.route?.path ?? '(no route)'}';
    final message =
        'The session of $route is read-only (session.read): $change is not '
        'saved.';
    if (App.tryMake<Application>()?.config.section<AppConfig>().debug ??
        false) {
      throw StateError(
        '$message Remove session.read from the route, or do not change '
        'the session there.',
      );
    }
    Log.logger.warning(message);
  }

  static bool _isAjax(Request request) =>
      request.header('x-requested-with') == 'XMLHttpRequest';

  /// Whether the browser fetches the page ahead (`Request::prefetch`): the
  /// visitor is not on it. `Sec-Purpose` may say more after a `;`.
  static bool _isPrefetch(Request request) =>
      const ['x-moz', 'purpose', 'sec-purpose'].any(
        (name) =>
            request.header(name)?.split(';').first.trim().toLowerCase() ==
            'prefetch',
      );
}

/// The `session.read` alias: a [StartSessionMiddleware] that loads the
/// session and writes nothing back, for a route that polls (#566).
///
/// A class of its own, so that a route can leave it out by name:
/// `.withoutMiddleware(['session.read'])` in a group that polls leaves the
/// `web` group's `session` in place, as `.withoutMiddleware(['session'])`
/// leaves this one.
final class ReadOnlySessionMiddleware extends StartSessionMiddleware {
  /// A session that is only read.
  const ReadOnlySessionMiddleware() : super._readOnly();
}

/// Laravel's `CookieValuePrefix`: an encrypted cookie's clear text starts
/// with `hmac_sha1(name . 'v2', key)` in hex and `|`, so a cookie cannot
/// be moved to another name.
abstract final class CookieValuePrefix {
  /// The value of the encrypted cookie [cookieName] Laravel checks.
  static String create(String cookieName, List<int> key) =>
      '${Hmac(sha1, key).convert(utf8.encode('${cookieName}v2'))}|';

  /// [create], kept for the next request: a page has the same few cookies
  /// every time. For [key]'s bytes as they are now.
  static String _of(String cookieName, List<int> key) {
    for (final kept in _kept) {
      if (kept.name == cookieName && _same(kept.key, key)) {
        return kept.prefix;
      }
    }
    final prefix = create(cookieName, key);
    // The names are the application's, or a client's that it once gave an
    // encrypted cookie: a few, and never more than these.
    if (_kept.length == _mostKept) {
      _kept.removeAt(0);
    }
    _kept.add((name: cookieName, key: List.of(key), prefix: prefix));
    return prefix;
  }

  static const int _mostKept = 16;
  static final List<({String name, List<int> key, String prefix})> _kept = [];

  static bool _same(List<int> a, List<int> b) {
    var difference = a.length ^ b.length;
    for (var i = 0; difference == 0 && i < a.length; i++) {
      difference |= a[i] ^ b[i];
    }
    return difference == 0;
  }

  /// The value without its 41-character prefix.
  static String remove(String value) =>
      value.length > 41 ? value.substring(41) : '';

  /// The value without its prefix when one of [keys] made it, else `null`.
  static String? validate(
    String cookieName,
    String value,
    Iterable<List<int>> keys,
  ) {
    for (final key in keys) {
      if (value.startsWith(_of(cookieName, key))) {
        return remove(value);
      }
    }
    return null;
  }
}

/// Encrypts every cookie the response sets and decrypts the ones the
/// request carries (Laravel's `EncryptCookies`, with `Crypt` and
/// [CookieValuePrefix]), so a Laravel application with the same `APP_KEY`
/// reads and writes the same cookies. A cookie that does not decrypt, or
/// was made for another name, is dropped from the request. [except]
/// names cookies left in clear.
///
/// The cookies of a request are decrypted once and those of its response
/// encrypted once: inside another of these (the `web` group around a
/// route that names its own, directly or under another alias), one only
/// calls the next layer, so the outer one's [except] is the one that
/// counts.
final class EncryptCookiesMiddleware implements PrioritizedMiddleware {
  @override
  MiddlewarePriority get priority => MiddlewarePriority.encryptCookies;

  /// Encrypts every cookie except [except], as Laravel's.
  const EncryptCookiesMiddleware({this.except = const <String>[]});

  /// Cookies left unencrypted.
  final List<String> except;

  /// Set on a request whose cookies one of these decrypted.
  static const String _decrypted = 'daravel_session.cookies_decrypted';

  @override
  Future<Response> handle(Request request, Next next) async {
    if (request.attributes[_decrypted] == true) {
      // An outer one decrypted them and encrypts the response.
      return next(request);
    }
    request.attributes[_decrypted] = true;
    final Encrypter encrypter;
    try {
      encrypter = Crypt.encrypter;
    } on ConfigException catch (error) {
      // Say who needed the key: a route may run the web group without
      // naming it (withRouting(web:)). The route's pattern, not the path
      // sent: a path can carry a token, and the message reaches logs.
      throw ConfigException(
        'EncryptCookiesMiddleware (encrypt_cookies, in the '
        "'web' middleware group) on ${request.methodText} "
        "${request.route?.path ?? '(no route)'}: ${error.message}",
      );
    }
    await _decrypt(request, encrypter);
    final response = await next(request);
    return _encrypt(response, encrypter);
  }

  Future<void> _decrypt(Request request, Encrypter encrypter) async {
    final cookies = <String, String>{};
    for (final MapEntry(key: name, :value) in request.cookies.entries) {
      if (except.contains(name)) {
        cookies[name] = value;
        continue;
      }
      try {
        final clear = await encrypter.decryptString(value);
        final valid = CookieValuePrefix.validate(name, clear, encrypter.keys);
        if (valid != null) {
          cookies[name] = valid;
        }
      } on DecryptException {
        // Not ours (or tampered with): dropped, as Laravel sets it to null.
      }
    }
    request.replaceCookies(cookies);
  }

  Future<Response> _encrypt(Response response, Encrypter encrypter) async {
    final lines = response.headers.all('set-cookie');
    if (lines.isEmpty) {
      return response;
    }
    final encrypted = <String>[];
    for (final line in lines) {
      final separator = line.indexOf('=');
      final end = line.indexOf(';');
      if (separator <= 0) {
        encrypted.add(line);
        continue;
      }
      final name = line.substring(0, separator);
      final rawValue = end == -1
          ? line.substring(separator + 1)
          : line.substring(separator + 1, end);
      final attributes = end == -1 ? '' : line.substring(end);
      if (except.contains(name) || rawValue == 'deleted') {
        encrypted.add(line);
        continue;
      }
      final value = Uri.decodeComponent(rawValue);
      final cipher = await encrypter.encryptString(
        CookieValuePrefix._of(name, encrypter.key) + value,
      );
      encrypted.add('$name=${phpRawUrlEncode(cipher)}$attributes');
    }
    return response.withHeaderList('set-cookie', encrypted);
  }
}

/// Laravel's `TokenMismatchException`: rendered as `419` with
/// `CSRF token mismatch.`
final class TokenMismatchException extends HttpException {
  /// A 419: the CSRF token is missing or wrong.
  const TokenMismatchException() : super(419, 'CSRF token mismatch.');
}

/// Laravel's `VerifyCsrfToken`: a `POST`, `PUT`, `PATCH` or `DELETE`
/// request must carry the session's token as the `_token` input, the
/// `X-CSRF-TOKEN` header or the `X-XSRF-TOKEN` header (the encrypted
/// `XSRF-TOKEN` cookie, which this middleware sets on every response so
/// Axios and Angular send it back). [except] lists paths that skip the
/// check (`'webhooks/*'`). Needs [StartSessionMiddleware] before it.
final class VerifyCsrfTokenMiddleware implements RunsBeforeBindings {
  /// Refuses state-changing requests without the session's CSRF token.
  const VerifyCsrfTokenMiddleware({
    this.except = const <String>[],
    this.addHttpCookie = true,
  });

  /// Paths (`webhooks/*`) or, with a scheme, whole URLs with their query
  /// (`https://shop.test/hooks/*`); a `*` stands for any text.
  final List<String> except;

  /// Whether to set the `XSRF-TOKEN` cookie.
  final bool addHttpCookie;

  @override
  Future<Response> handle(Request request, Next next) async {
    final session = request.sessionOrNull;
    if (session == null) {
      throw StateError(
        'VerifyCsrfTokenMiddleware needs StartSessionMiddleware before it.',
      );
    }
    if (_isReading(request) ||
        _isExcepted(request) ||
        await _tokensMatch(request, session)) {
      final response = await next(request);
      // A read-only session sets no cookie: a poll that ends after a
      // logout would put the old token back. One that could not be read has
      // no token to set.
      if (!addHttpCookie || session.isReadOnly || session.isUnavailable) {
        return response;
      }
      final config = App.make<SessionManager>().config;
      return response.withCookie(
        'XSRF-TOKEN',
        session.token ?? '',
        maxAge: config.lifetime,
        path: config.path,
        domain: config.domain,
        secure: config.secure,
        httpOnly: false,
        sameSite: config.sameSite,
        partitioned: config.partitioned,
      );
    }
    throw const TokenMismatchException();
  }

  static bool _isReading(Request request) =>
      const {'HEAD', 'GET', 'OPTIONS'}.contains(request.method);

  /// Laravel's `ExcludesPaths`, but for one thing: a pattern that does not
  /// begin with a scheme is of the path only, and a `*` in a scheme is one of
  /// that. Laravel looks for each in the whole URL as well, where `*webhook`
  /// exempts `/account?next=webhook`.
  bool _isExcepted(Request request) {
    final path = _trimmed(request.path);
    for (final pattern in except) {
      final clean = _trimmed(pattern);
      if (clean == path) {
        return true;
      }
      final scheme = _scheme.stringMatch(pattern) ?? '';
      if (scheme.length > clean.length) {
        continue; // Nothing but a scheme.
      }
      final matches = RegExp(
        '^${_expression(scheme, '[^/]*')}'
        '${_expression(clean.substring(scheme.length), '.*')}\$',
        dotAll: true,
      ).hasMatch;
      if (matches(scheme.isEmpty ? path : request.fullUrl)) {
        return true;
      }
    }
    return false;
  }

  /// `https://`, `http*://` or `*://`.
  static final RegExp _scheme = RegExp(
    r'^(?:\*|[a-z][a-z0-9+.-]*\*?)://',
    caseSensitive: false,
  );

  static String _expression(String pattern, String any) =>
      pattern.split('*').map(RegExp.escape).join(any);

  static String _trimmed(String path) =>
      path.replaceAll(RegExp(r'^/+|/+$'), '');

  Future<bool> _tokensMatch(Request request, Session session) async {
    final expected = session.token;
    final actual = await _tokenFromRequest(request);
    if (expected == null || actual == null || actual.isEmpty) {
      return false;
    }
    return _constantTimeEquals(expected, actual);
  }

  static bool _constantTimeEquals(String a, String b) {
    final x = utf8.encode(a);
    final y = utf8.encode(b);
    var diff = x.length ^ y.length;
    for (var i = 0; i < x.length && i < y.length; i++) {
      diff |= x[i] ^ y[i];
    }
    return diff == 0;
  }

  Future<String?> _tokenFromRequest(Request request) async {
    final input = await request.input<Object?>('_token');
    if (input is String && input.isNotEmpty) {
      return input;
    }
    final header = request.header('x-csrf-token');
    if (header != null && header.isNotEmpty) {
      return header;
    }
    final xsrf = request.header('x-xsrf-token');
    if (xsrf != null && xsrf.isNotEmpty) {
      try {
        return CookieValuePrefix.remove(
          await Crypt.encrypter.decryptString(xsrf),
        );
      } on DecryptException {
        return '';
      }
    }
    return null;
  }
}
