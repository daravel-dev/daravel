import 'package:daravel/daravel.dart';

import 'config.dart';
import 'guard.dart';
import 'manager.dart';
import 'middleware.dart';
import 'session.dart';

/// Never flashed (`$dontFlash` of Laravel's exception handler); keys in dot
/// notation as `Arr::forget` reads them. `withSession(dontFlash:)` adds to
/// them.
const Set<String> defaultDontFlash = {
  'current_password',
  'password',
  'password_confirmation',
};

/// `Handler::invalid()`: a browser or an Inertia visit goes back with the
/// errors and its input flashed, without uploaded files at any depth
/// (`RedirectResponse::removeFilesFromInput`) and without the
/// [defaultDontFlash] keys. Clients expecting JSON, requests without a
/// session and requests with a read-only one (`session.read`, which keeps
/// no flash data) or one that could not be read fall through to the 422.
///
/// See [Session.flashErrors] for a page Laravel renders from this session.
Future<Response?> redirectInvalidRequest(
  ValidationException error,
  Request request,
) => _redirectInvalid(error, request, defaultDontFlash);

Future<Response?> _redirectInvalid(
  ValidationException error,
  Request request,
  Set<String> dontFlash,
) async {
  final session = Session.current;
  if (session == null ||
      session.isReadOnly ||
      session.isUnavailable ||
      request.expectsJson) {
    return null;
  }
  Map<String, Object?> sent;
  try {
    sent = await request.all();
  } on HttpException {
    // The body is what the application refuses with an error of its own: the
    // visitor gets the form back without it.
    sent = request.queryInput;
  }
  var input = flashableInput(sent);
  for (final key in dontFlash) {
    input = _forget(input, key)! as Map<String, Object?>;
  }
  session
    ..flashErrors(error.errors)
    ..flash('_old_input', input);
  return Response.back(request, previous: session.previousUrl);
}

/// Laravel's `redirect()->guest()`: when a guest the `auth` middleware
/// refused is sent to the login page ([guestRedirectFor]), the session
/// keeps the URL to come back to ([Session.intendedUrl]), and the default
/// renderer then answers with the redirect (this returns `null`).
///
/// The URL is the request's own for a `GET` page, the page htmx is on for
/// an htmx request that is not a boosted navigation (`HX-Current-URL`),
/// and otherwise (a `POST`, and `HEAD` as Laravel reads it) the page the
/// request came from: the `Referer` when it is a URL of this site's origin
/// ([Request.isSameOrigin]), else the session's previous URL, else `/`. A
/// URL of another site is never kept, and
/// [RequestSession.redirectIntended] checks again what it reads. A read-only
/// session (`session.read`) keeps none: nobody wants to come back to a poll.
Future<Response?> rememberIntendedUrl(
  AuthenticationException error,
  Request request,
) async {
  final session = Session.current;
  if (session == null ||
      session.isReadOnly ||
      session.isUnavailable ||
      guestRedirectFor(request, redirectTo: error.redirectTo) == null) {
    return null;
  }
  session.intendedUrl = _intendedUrl(request, session);
  return null;
}

String _intendedUrl(Request request, Session session) {
  final headers = request.headers;
  final htmx = headers.first('hx-request') == 'true';
  final boosted = headers.first('hx-boosted') == 'true';
  if (htmx && !boosted) {
    if (_sameSite(request, headers.first('hx-current-url')) case final url?) {
      return url;
    }
  } else if (request.method == 'GET' && request.route != null) {
    final query = request.uri.query;
    return query.isEmpty ? request.url : '${request.url}?$query';
  }
  return _sameSite(request, headers.first('referer')) ??
      session.previousUrl ??
      '/';
}

/// [url] when it is an absolute URL of [request]'s own origin
/// ([Request.isSameOrigin]).
String? _sameSite(Request request, String? url) =>
    url != null && request.isSameOrigin(url) ? url : null;

/// [input] without uploaded files, at any depth, as Laravel's
/// `RedirectResponse::removeFilesFromInput`. A list that loses an element
/// keeps the indices of the others, as a PHP array does after `unset`: it
/// becomes a map of them (`old('photos.1')` still finds the second).
Map<String, Object?> flashableInput(Map<String, Object?> input) =>
    _withoutFiles(input)! as Map<String, Object?>;

Object? _withoutFiles(Object? value) => switch (value) {
  final Map<Object?, Object?> map => <String, Object?>{
    for (final MapEntry(:key, :value) in map.entries)
      if (value is! UploadedFile) '$key': _withoutFiles(value),
  },
  final List<Object?> list when list.any((e) => e is UploadedFile) =>
    <String, Object?>{
      for (var i = 0; i < list.length; i++)
        if (list[i] is! UploadedFile) '$i': _withoutFiles(list[i]),
    },
  final List<Object?> list => [for (final e in list) _withoutFiles(e)],
  _ => value,
};

/// [value] without [key], as `Arr::forget`: the key itself when the top
/// level has it, else its dot-notation path through maps and lists.
Object? _forget(Object? value, String key) {
  if (value is Map<String, Object?> && value.containsKey(key)) {
    return {...value}..remove(key);
  }
  return _forgetPath(value, key.split('.'));
}

Object? _forgetPath(Object? value, List<String> parts) {
  final part = parts.first;
  final rest = parts.sublist(1);
  switch (value) {
    case final Map<String, Object?> map when map.containsKey(part):
      return rest.isEmpty
          ? ({...map}..remove(part))
          : {...map, part: _forgetPath(map[part], rest)};
    case final List<Object?> list:
      final index = int.tryParse(part);
      if (index == null || index < 0 || index >= list.length) {
        return list;
      }
      if (rest.isNotEmpty) {
        return [...list]..[index] = _forgetPath(list[index], rest);
      }
      // Unset in a PHP list: the others keep their indices.
      return <String, Object?>{
        for (var i = 0; i < list.length; i++)
          if (i != index) '$i': list[i],
      };
    default:
      return value;
  }
}

/// The session settings that keep sessions in each isolate, for
/// `APP_ISOLATES=auto` (held to one isolate) and a server of several
/// (its advice): the `array` driver, and the `cache` driver on a store of
/// one isolate (`SESSION_STORE=memory`, or `CACHE_STORE=memory` when
/// `SESSION_STORE` is unset); and in each process, for a server of
/// several processes (its advice): the `cache` driver on the `process`
/// store. A driver of [SessionManager.extend] is its own to say.
Iterable<IsolateScopedSetting> _sessionsInEachIsolate(
  IsolateStateQuery query,
) sync* {
  final config =
      query.app?.config.section<SessionConfig>() ??
      SessionConfig.fromEnv(query.env);
  const lost =
      'a login handled by one is unknown to the others, which log the user '
      'out and refuse its CSRF token.';
  switch (config.driver) {
    case 'array':
      yield (
        setting: 'SESSION_DRIVER=array',
        advice:
            'SESSION_DRIVER=array keeps sessions in each isolate: $lost Use '
            'the database, file or redis driver, or cache on a store the '
            'isolates share (process, the default).',
        scope: StateScope.isolate,
      );
    case 'cache':
      final setting = config.store == null
          ? 'SESSION_DRIVER=cache'
          : 'SESSION_STORE=${config.store}';
      switch (query.cacheStoreScope(config.store)) {
        case StateScope.isolate:
          yield (
            setting: setting,
            advice:
                '$setting keeps sessions in a cache store of each isolate: '
                '$lost Use SESSION_STORE=process (or database or redis), or '
                'another driver.',
            scope: StateScope.isolate,
          );
        case StateScope.process:
          yield (
            setting: setting,
            advice:
                '$setting keeps sessions in a cache store of each process: '
                '$lost Use SESSION_STORE=database or redis, or another '
                'driver.',
            scope: StateScope.process,
          );
        case StateScope.cluster || null:
          break;
      }
  }
}

/// `withSession()` on the application builder.
extension SessionApplicationBuilder on ApplicationBuilder {
  /// Adds Laravel-compatible sessions (`SESSION_*` settings):
  ///
  /// - the [SessionManager] with the `file`, `database`, `cache` and
  ///   `array` drivers (`withRedis()` from `daravel_redis` adds `redis`);
  /// - the `encrypt_cookies`, `session` and `csrf` middleware aliases, and
  ///   the `web` group that runs the three in Laravel's order;
  /// - the `auth.session` alias ([AuthenticateSessionMiddleware]), last in the
  ///   `web` group with [authenticateSessions] (Laravel's
  ///   `$middleware->authenticateSessions()`): a new password logs the user's
  ///   other devices out. Then no web route may name it itself;
  /// - `request.session` and `Session.current` inside those routes.
  ///
  /// `withRouting(web:)` routes run the `web` group (unless its
  /// `webMiddleware:` says otherwise, or the web routes name the group or
  /// its middleware themselves: then each runs what it names); other routes that need a session
  /// name it: `router.group((r) {...}, middleware: ['web'])`. With the
  /// `database` driver, add [CreateSessionsTable] to the migrations.
  ///
  /// [dontFlash] adds keys (dot notation) that a failed validation does not
  /// flash back, to [defaultDontFlash] (Laravel's
  /// `$exceptions->dontFlash([...])`).
  ApplicationBuilder withSession({
    bool authenticateSessions = false,
    List<String> csrfExcept = const <String>[],
    List<String> cookiesExcept = const <String>[],
    List<String> dontFlash = const <String>[],
  }) => withConfig<SessionConfig>(SessionConfig.fromEnv)
      .withConfigCheck(SessionConfig.check)
      .withIsolateState(
        _sessionsInEachIsolate,
        settings: const ['SESSION_DRIVER', 'SESSION_STORE'],
      )
      .withBindings((container) {
        container.singleton<SessionManager>(
          (c) => SessionManager(
            c.make<ConfigRepository>().section<SessionConfig>(),
            basePath: c.make<Application>().basePath,
          ),
        );
        final keys = {...defaultDontFlash, ...dontFlash};
        container.make<ExceptionHandler>()
          ..render<ValidationException>(
            (error, request) => _redirectInvalid(error, request, keys),
          )
          ..render<AuthenticationException>(rememberIntendedUrl);
      })
      .withMiddleware(
        (middleware) => middleware
          ..alias(
            'encrypt_cookies',
            EncryptCookiesMiddleware(except: cookiesExcept),
          )
          ..alias('session', const StartSessionMiddleware())
          ..alias('session.read', const ReadOnlySessionMiddleware())
          ..alias('csrf', VerifyCsrfTokenMiddleware(except: csrfExcept))
          ..alias('auth.session', const AuthenticateSessionMiddleware())
          ..group('web', [
            'encrypt_cookies',
            'session',
            'csrf',
            if (authenticateSessions) 'auth.session',
          ]),
      );
}
