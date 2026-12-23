import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:daravel/daravel.dart';

import 'idempotent_route.dart';
import 'session.dart';

/// Laravel's `SessionGuard`: the user id lives in the session under the same
/// `login_web_<sha1>` key, so a user logged in on either side of a shared
/// store is logged in on both.
///
/// Register it with `auth.session<User>('web', provider)` in `withAuth`, on
/// routes in the `web` group. "Remember me" uses Laravel's
/// `remember_web_<sha1>` cookie, the `remember_token` column and the third
/// segment each version writes, and needs `EncryptCookiesMiddleware`.
final class SessionGuard<T extends Authenticatable> extends RequestGuard<T>
    implements StatefulGuard<T> {
  /// A guard keeping the user in the session, as Laravel's `web` guard.
  SessionGuard({
    required super.name,
    required UserProvider<T> provider,
    this.hashKey,
  }) : super(provider: provider);

  /// `sha1('Illuminate\Auth\SessionGuard')`, the class name in Laravel's key.
  static const String _classHash = '59ba36addc2b2f9401580f014c7f58ea4e30989d';

  /// `APP_KEY`, the key of [hashPasswordForCookie].
  final String? hashKey;

  /// Laravel's `getName()`.
  String get sessionKey => sessionKeyOf(name);

  /// The [sessionKey] of the guard called [name].
  static String sessionKeyOf(String name) => 'login_${name}_$_classHash';

  /// Whether a session holds a user of some session guard under [key].
  static bool isSessionKey(String key) =>
      key.startsWith('login_') && key.endsWith('_$_classHash');

  /// Laravel's `getRecallerName()`.
  String get recallerName => 'remember_${name}_$_classHash';

  /// `SessionGuard::$rememberDuration`: five years.
  static const Duration rememberDuration = Duration(minutes: 2628000);

  String get _viaRememberAttribute => 'daravel.via_remember.$name';

  /// Laravel's `$loggedOut`: set by [logout], so that the rest of the
  /// request finds no user, not even through a remember cookie a read-only
  /// session leaves in place.
  String get _loggedOutAttribute => 'daravel.logged_out.$name';

  /// Laravel's `viaRemember()`: this request's user came from the remember
  /// cookie. Kept on the request, because the guard is shared by every
  /// request of the isolate. As in Laravel, it is known once the user was
  /// resolved, and the next request has a session instead.
  bool get viaRemember =>
      AuthScope.request()?.attributes[_viaRememberAttribute] == true;

  /// The session key `AuthenticateSession` compares.
  String get passwordHashKey => 'password_hash_$name';

  Session get _session =>
      Session.current ??
      (throw StateError(
        'The session guard [$name] needs a session: put the route in the '
        '`web` group.',
      ));

  @override
  Future<T?> resolveUser(Request request) async {
    final session = Session.current;
    if (session == null || request.attributes[_loggedOutAttribute] == true) {
      return null;
    }
    final outage = session.outage;
    // One that could not be read may still know a user of this guard.
    final id = session.isUnavailable ? null : session.get<Object>(sessionKey);
    final user = id == null ? null : await provider!.retrieveById(id);
    if (user != null) {
      return user;
    }
    final remembered = outage == null
        ? await _userFromRecaller(request)
        // The users may be out of reach with the sessions.
        : await ServiceUnavailableHttpException.guard(
            () => _userFromRecaller(request),
          );
    if (remembered != null) {
      request.attributes[_viaRememberAttribute] = true;
      // A read-only session (a polling route) keeps its id: the user is
      // known for this request, and the next page logs them in. So does one
      // that could not be read, which may be there again by then.
      if (!session.isReadOnly && !session.isUnavailable) {
        await _updateSession(session, remembered);
      }
    } else if (id == null && outage != null) {
      throw outage;
    }
    return remembered;
  }

  /// `userFromRecaller`: `id|token|hash`. From Laravel 12 the hash must
  /// be the password's HMAC, or the bare hash older versions wrote.
  Future<T?> _userFromRecaller(Request request) async {
    final segments = _recallerSegments(request.cookie(recallerName));
    if (segments == null) {
      return null;
    }
    final Object id = int.tryParse(segments[0]) ?? segments[0];
    final user = await provider!.retrieveByToken(id, segments[1]);
    if (user == null || currentLaravelCompat() < 12) {
      return user;
    }
    final password = user.authPassword;
    if (password == null) {
      return null;
    }
    return constantTimeEquals(hashPasswordForCookie(password), segments[2]) ||
            constantTimeEquals(password, segments[2])
        ? user
        : null;
  }

  static List<String>? _recallerSegments(String? recaller) {
    final segments = recaller?.split('|');
    return segments == null ||
            segments.length < 3 ||
            segments[0].trim().isEmpty ||
            segments[1].trim().isEmpty
        ? null
        : segments;
  }

  Future<void> _updateSession(Session session, T user) async {
    session.put(sessionKey, user.authIdentifier);
    await session.regenerate(destroy: true);
  }

  /// Logs in the user the [credentials] identify. A failed attempt takes
  /// the time of a password check whatever the reason it failed.
  @override
  Future<bool> attempt(
    Map<String, Object?> credentials, {
    bool remember = false,
  }) async {
    final provider = this.provider!;
    final user = await provider.retrieveByCredentials(credentials);
    if (user == null) {
      await equalizeLoginTiming(credentials, provider: provider);
      return false;
    }
    if (!await provider.validateCredentials(user, credentials)) {
      return false;
    }
    await provider.rehashPasswordIfRequired(user, credentials);
    await login(user, remember: remember);
    return true;
  }

  /// Stores [user] in the session and gives it a new id and CSRF token, so
  /// an id fixed before the login is worthless after it.
  ///
  /// On a read-only session (`session.read`) it is a write: refused in
  /// debug mode, otherwise logged, and the user is logged in for this
  /// request only, without a remember cookie or a new remember token.
  ///
  /// Without [remember], the remember cookie of another user is forgotten;
  /// one of [user] stays, as in Laravel.
  ///
  /// When the session could not be read ([Session.isUnavailable]) the login
  /// makes a new one, which holds [user] alone. The old one is left as it is,
  /// until its lifetime is over.
  @override
  Future<void> login(T user, {bool remember = false}) async {
    final session = _session..startAnew();
    AuthScope.request()?.attributes.remove(_loggedOutAttribute);
    await _updateSession(session, user);
    // Laravel 12 added this entry; older versions keep none on login.
    if (currentLaravelCompat() >= 12) {
      final password = user.authPassword;
      if (password != null && password.isNotEmpty) {
        session.put(passwordHashKey, hashPasswordForCookie(password));
      }
    }
    // A read-only session writes nothing, the user's remember token
    // included: the login holds for this request only.
    if (!session.isReadOnly) {
      if (remember) {
        await _queueRecaller(session, user);
      } else {
        _forgetRecallerOfAnother(session, user);
      }
    }
    setUser(user);
  }

  /// Laravel keeps the cookie of whoever used the browser before. It would
  /// log them in once the session of [user] is over or cannot be read. Their
  /// remember token stays: it is that of their other devices too.
  void _forgetRecallerOfAnother(Session session, T user) {
    final queued = session.queuedCookies[recallerName];
    final segments = _recallerSegments(
      queued == null ? AuthScope.request()?.cookie(recallerName) : queued.$1,
    );
    if (segments != null && segments[0] != '${user.authIdentifier}') {
      session.queuedCookies[recallerName] = (null, null);
    }
  }

  Future<void> _queueRecaller(Session session, T user) async {
    var token = user.rememberToken;
    if (token == null || token.isEmpty) {
      token = await _cycleRememberToken(user);
    }
    final password = user.authPassword ?? '';
    final hash = currentLaravelCompat() >= 12
        ? hashPasswordForCookie(password)
        : password;
    session.queuedCookies[recallerName] = (
      '${user.authIdentifier}|$token|$hash',
      rememberDuration,
    );
  }

  Future<String> _cycleRememberToken(T user) async {
    final token = Str.random(60);
    await provider!.updateRememberToken(user, token);
    return token;
  }

  /// Forgets the user and gives the session a new id, so that a request that
  /// is still running with the old one cannot save the user back. The rest of
  /// the session stays, as with Laravel's guard: call `session.invalidate()`
  /// too on a logout route. A session that could not be read cannot be ended:
  /// a [ServiceUnavailableHttpException].
  ///
  /// Runs to its end also when the request is cancelled meanwhile: of half a
  /// logout, a new remember token may be all there is.
  ///
  /// On a read-only session (`session.read`) it is a write like any other:
  /// refused in debug mode, otherwise logged, and the user is forgotten
  /// for this request only. The remember cookie and the remember token in
  /// the database are left as they are.
  @override
  Future<void> logout() => CancellationToken.uncancellable(() async {
    final session = _session..checkEnds();
    final current = await user();
    session.forget(sessionKey);
    warnOfIdempotentRoute();
    AuthScope.request()?.attributes[_loggedOutAttribute] = true;
    if (session.isReadOnly) {
      forgetUser();
      return;
    }
    if (AuthScope.request()?.cookie(recallerName) != null) {
      session.queuedCookies[recallerName] = (null, null);
    }
    final token = current?.rememberToken;
    if (current != null && token != null && token.isNotEmpty) {
      await _cycleRememberToken(current);
    }
    // After the remember token: a request that finds the session gone would
    // log in again with the old one.
    await session.migrate(destroy: true);
    forgetUser();
  });

  /// Laravel's `hashPasswordForCookie`.
  String hashPasswordForCookie(String passwordHash) => Hmac(
    sha256,
    utf8.encode(hashKey ?? 'base-key-for-password-hash-mac'),
  ).convert(utf8.encode(passwordHash)).toString();
}

/// `auth.session<User>('web', provider)` in `withAuth`.
extension SessionAuthManager on AuthManager {
  /// Registers a [SessionGuard] called [name].
  SessionGuard<T> session<T extends Authenticatable>(
    String name,
    UserProvider<T> provider,
  ) {
    final guard = SessionGuard<T>(
      name: name,
      provider: provider,
      hashKey: appKey,
    );
    register(name, guard);
    return guard;
  }
}
