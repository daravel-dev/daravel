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
  ///
  /// Throws [ConfigException] for a [name] that holds a dot: the session takes
  /// a dot in a key for a path, so it would keep the user of such a guard in
  /// another place than [sessionKey].
  SessionGuard({
    required super.name,
    required UserProvider<T> provider,
    this.hashKey,
  }) : super(provider: provider) {
    if (name.contains('.')) {
      throw ConfigException(
        'The session guard [$name] cannot have a dot in its name: the session '
        'would take the name for a path. Rename it, as [my-app] for '
        '[my.app], wherever the application names it.',
      );
    }
  }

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

  /// The session key [AuthenticateSessionMiddleware] compares, and Laravel's
  /// `AuthenticateSession`.
  String get passwordHashKey => 'password_hash_$name';

  /// The remember cookie this request came with logs its user in: true.
  String get _recallerCountsAttribute => 'daravel.recaller_counts.$name';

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
      request.attributes[_recallerCountsAttribute] = true;
      // A read-only session (a polling route) keeps its id: the user is
      // known for this request, and the next page logs them in. So does one
      // that could not be read, which may be there again by then, and one that
      // is being stored.
      if (!session.isReadOnly &&
          !session.isUnavailable &&
          !session.isBeingStored) {
        await _updateSession(session, remembered);
      }
    } else if (id == null && outage != null) {
      throw outage;
    }
    return remembered;
  }

  /// `userFromRecaller`: `id|token|hash`. The hash must be that of the user's
  /// password ([_fits]), whatever `COMPAT_LARAVEL_VERSION` is: that says how a
  /// hash is written, not whether it is compared. Laravel 11 and older compare
  /// it in `AuthenticateSession` only, which a login on another route gets
  /// past.
  Future<T?> _userFromRecaller(Request request) async {
    final segments = _recallerSegments(request.cookie(recallerName));
    if (segments == null) {
      return null;
    }
    final id = _userId(segments[0]);
    final user = await provider!.retrieveByToken(id, segments[1]);
    final password = user?.authPassword;
    // Laravel 11 and older let a user without a password in.
    if (currentLaravelCompat() < 12 && (password == null || password.isEmpty)) {
      return user;
    }
    return password != null && _fits(password, segments[2]) ? user : null;
  }

  /// The id [text] of a remember cookie as the users have it: digits are a
  /// number, unless the key of the model is text.
  Object _userId(String text) => switch (provider) {
    ModelUserProvider<T>(
      definition: ModelDefinition(
        keyType: KeyType.string || KeyType.uuid || KeyType.ulid,
      ),
    ) =>
      text,
    _ => switch (int.tryParse(text)) {
      // `0007` is another key than `7` where keys are texts.
      final number? when '$number' == text => number,
      _ => text,
    },
  };

  /// Whether [stored], from a session or a remember cookie, is of the password
  /// hash [password]: its HMAC, or the hash itself, which Laravel wrote before
  /// 12.45. Also the HMAC with a key of `APP_PREVIOUS_KEYS`: a new `APP_KEY`
  /// is no new password.
  bool _fits(String password, String stored) => [
    password,
    hashPasswordForCookie(password),
    for (final key in _previousKeys()) _hmac(password, key),
  ].fold(false, (fits, one) => constantTimeEquals(one, stored) || fits);

  static List<String> _previousKeys() =>
      Container.currentOrNull
          ?.tryMake<ConfigRepository>()
          ?.section<AppConfig>()
          .previousKeys ??
      const [];

  /// What a session ([passwordHashKey]) and a remember cookie hold for the
  /// password hash [password]: the HMAC, or the hash itself as Laravel 11 and
  /// older compare it.
  String _written(String password) =>
      currentLaravelCompat() >= 12 ? hashPasswordForCookie(password) : password;

  /// Sets the [passwordHashKey] of [session] to the password of [user]; none
  /// for a user without one.
  void _putEntry(Session session, Authenticatable user) {
    final password = user.authPassword;
    if (password == null || password.isEmpty) {
      session.forget(passwordHashKey);
    } else {
      session.put(passwordHashKey, _written(password));
    }
  }

  /// Whether [session] is logged in as [user] with this guard, rather than
  /// [user] set for the request only ([setUser]), who may be a model that is
  /// not saved yet and has no id.
  bool _holds(Session session, Authenticatable user) {
    final Object id;
    try {
      id = user.authIdentifier;
    } on StateError {
      return false;
    }
    return '${session.get<Object>(sessionKey)}' == '$id';
  }

  /// Every session guard of the application.
  static List<SessionGuard<Authenticatable>> _all() {
    final auth = Container.current.make<AuthManager>();
    return [
      for (final name in auth.guardNames)
        if (auth.guard(name) case final SessionGuard<Authenticatable> guard)
          guard,
    ];
  }

  /// Whether the password of [user] is the stored one, and not one whose
  /// transaction rolled back. No when nobody can say: an outage rolls back
  /// more often than it comes just after a commit.
  Future<bool> _isStored(Authenticatable user) async {
    try {
      final now = await provider!.retrieveById(user.authIdentifier);
      return now?.authPassword == user.authPassword;
    } on Exception {
      return false;
    }
  }

  /// Notes whether the browser's remember cookie still logs [user] in, with
  /// its token and its password. Before either changes: one that counts no
  /// more must not be renewed ([_renewRecaller]).
  void _noteRecaller(Session session, Authenticatable user) {
    final request = AuthScope.request();
    final segments = _recallerSegments(request?.cookie(recallerName));
    final (token, password) = (user.rememberToken, user.authPassword);
    if (segments == null || token == null || password == null) {
      return;
    }
    // A route may have stored the new password already: the session still has
    // the one it was logged in with.
    final entry = session.get<Object>(passwordHashKey);
    if (segments[0] == '${user.authIdentifier}' &&
        constantTimeEquals(token, segments[1]) &&
        (_fits(password, segments[2]) ||
            entry is String && constantTimeEquals(entry, segments[2]))) {
      request!.attributes[_recallerCountsAttribute] = true;
    }
  }

  /// Makes the remember cookie of [user] anew when the browser has one that
  /// counted before the change, or gets one from this request.
  Future<void> _renewRecaller(Session session, T user) async {
    if (_rememberedId(session) == '${user.authIdentifier}' &&
        (session.queuedCookies.containsKey(recallerName) ||
            AuthScope.request()?.attributes[_recallerCountsAttribute] ==
                true)) {
      await _queueRecaller(session, user);
    }
  }

  /// Sets the entry for the new password of [user], and renews the remember
  /// cookie, for every guard that has this same user logged in to [session]:
  /// another one read them with the old password, and would end the session.
  static Future<void> _keepLoggedIn(
    Session session,
    Authenticatable user,
  ) async {
    for (final guard in _all()) {
      if (!guard._holds(session, user)) {
        continue;
      }
      final own = await guard.user();
      if (own != null && own.runtimeType == user.runtimeType) {
        guard
          ..setUser(user)
          .._putEntry(session, user);
        await guard._renewRecaller(session, user);
      }
    }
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
    // Laravel 11 and older leave this to AuthenticateSession. A session without
    // it does not say which password it was made with, and fits any later one.
    _putEntry(session, user);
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
    final id = _rememberedId(session);
    if (id != null && id != '${user.authIdentifier}') {
      session.queuedCookies[recallerName] = (null, null);
    }
  }

  /// The user the browser's remember cookie names once it has the answer of
  /// this request.
  String? _rememberedId(Session session) {
    final queued = session.queuedCookies[recallerName];
    return _recallerSegments(
      queued == null ? AuthScope.request()?.cookie(recallerName) : queued.$1,
    )?.first;
  }

  Future<void> _queueRecaller(Session session, T user) async {
    var token = user.rememberToken;
    if (token == null || token.isEmpty) {
      token = await _cycleRememberToken(user);
    }
    final hash = _written(user.authPassword ?? '');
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
    session
      ..forget(sessionKey)
      ..forget(passwordHashKey);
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

  /// Logs the user out everywhere but here (Laravel's `logoutOtherDevices`).
  /// [password] is their present one: it is stored as a new hash, so their
  /// other sessions no longer fit it, and with a new remember token their
  /// remember cookies count no more. A cookie of this device is renewed.
  ///
  /// The other sessions end at their next request, on the routes that run
  /// [AuthenticateSessionMiddleware]; without it they stay logged in.
  ///
  /// This session gets a new id first, so that a request of this device that
  /// is running beside it cannot save the old entry back. Call it before the
  /// route stores another password, and outside `DB.transaction`.
  ///
  /// Throws an [ArgumentError] when [password] is not the user's: validate it
  /// before (`Rules.currentPassword`). Does nothing for a guest. A
  /// [StateError] on a read-only session (`session.read`).
  Future<void> logoutOtherDevices(String password) async {
    final session = _session..checkEnds();
    final current = await user();
    if (current == null) {
      return;
    }
    if (session.isReadOnly) {
      throw StateError(
        'logoutOtherDevices() changes the session: take session.read off the '
        'route.',
      );
    }
    final provider = this.provider!;
    final credentials = {
      'password': password,
      if (provider case ModelUserProvider(:final passwordKey))
        passwordKey: password,
    };
    if (!await provider.validateCredentials(current, credentials)) {
      throw ArgumentError(
        'The given password does not match the current password.',
      );
    }
    // Of a half one, a new password hash may be all there is: this device
    // would be logged out too.
    await CancellationToken.uncancellable(() async {
      // Before the hash: a request that meets the new one with the old
      // session then finds that it has moved, and leaves it alone.
      await session.migrate(destroy: true);
      for (final guard in _all()) {
        guard._noteRecaller(session, current);
      }
      final old = current.authPassword;
      await provider.rehashPasswordIfRequired(
        current,
        credentials,
        force: true,
      );
      if (current.authPassword == old) {
        throw StateError(
          'logoutOtherDevices(): ${provider.runtimeType}'
          '.rehashPasswordIfRequired(force: true) gave the user no new hash.',
        );
      }
      if (_holds(session, current)) {
        _putEntry(session, current);
      }
      if (current.rememberToken case final token? when token.isNotEmpty) {
        await _cycleRememberToken(current);
      }
      await _renewRecaller(session, current);
      // Last: the users of the other guards may be out of reach.
      await _keepLoggedIn(session, current);
    });
  }

  /// Laravel's `hashPasswordForCookie`.
  String hashPasswordForCookie(String passwordHash) =>
      _hmac(passwordHash, hashKey ?? 'base-key-for-password-hash-mac');

  static String _hmac(String text, String key) =>
      '${Hmac(sha256, utf8.encode(key)).convert(utf8.encode(text))}';
}

/// Ends a session whose user has another password by now (Laravel's
/// `AuthenticateSession`, the `auth.session` alias): the user changed it on
/// another device, or called [SessionGuard.logoutOtherDevices] there. The
/// session is emptied, the remember cookie forgotten, and the request gets
/// the 401 or the redirect to the login page of the `auth` middleware.
///
/// Every [SessionGuard] is compared that has a user in the session, whichever
/// the route asks; one user whose password changed ends the whole session. A
/// session without the entry (`password_hash_<guard>`) gets it. A remember
/// cookie made with the old password logs nobody in.
///
/// The session in which a route stores the new password goes on, with a new
/// id, when the route saves the very user the guard gave it and saves them no
/// more after that. A user that is no [Model] has to be saved first, and then
/// [SessionGuard.logoutOtherDevices] called with the new password.
///
/// It reads the users of the session on each request, also of a page that
/// does not ask for them. While they cannot be read the answer is 503, and
/// the session stays as it is.
///
/// Runs after the session: `withSession(authenticateSessions: true)` puts it
/// in the `web` group.
final class AuthenticateSessionMiddleware implements PrioritizedMiddleware {
  @override
  MiddlewarePriority get priority => MiddlewarePriority.authenticateSession;

  /// Compares the passwords of the session's users.
  const AuthenticateSessionMiddleware();

  @override
  Future<Response> handle(Request request, Next next) async {
    final session = request.sessionOrNull;
    if (session == null) {
      return next(request);
    }
    final guards = SessionGuard._all();
    // Of one that could not be read nobody knows the users: a guard says so
    // when it is asked.
    if (!session.isUnavailable) {
      for (final guard in guards) {
        if (!session.has(guard.sessionKey)) {
          continue;
        }
        final Authenticatable? user;
        try {
          user = await ServiceUnavailableHttpException.guard(guard.user);
        } on ServiceUnavailableHttpException {
          // The page the visitor asks for again shows its message then.
          if (!session.isReadOnly) {
            session.reflash();
          }
          rethrow;
        }
        final password = user?.authPassword;
        if (user == null ||
            password == null ||
            password.isEmpty ||
            !guard._holds(session, user)) {
          continue;
        }
        final entry = session.get<Object>(guard.passwordHashKey);
        if (entry == null) {
          if (!session.isReadOnly) {
            guard._putEntry(session, user);
          }
        } else if (entry is! String || !guard._fits(password, entry)) {
          await _end(request, session, guard, guards);
        }
        guard._noteRecaller(session, user);
      }
    }
    final id = session.id;
    final response = await next(request);
    if (session.isReadOnly || session.isUnavailable || session.isGone) {
      return response;
    }
    var changed = false;
    for (final guard in guards) {
      final user = AuthScope.state().users[guard.name];
      final password = user?.authPassword;
      if (user == null ||
          password == null ||
          password.isEmpty ||
          !guard._holds(session, user)) {
        continue;
      }
      final entry = session.get<Object>(guard.passwordHashKey);
      if (entry == null) {
        guard._putEntry(session, user); // A first password.
      } else if (entry is String && guard._fits(password, entry)) {
        // The same password: at most in the form of another version or key.
        session.rewriteHash(guard.passwordHashKey, guard._written(password));
      } else if (user case final Model model
          when model.wasChanged(user.authPasswordName) &&
              await guard._isStored(user)) {
        await SessionGuard._keepLoggedIn(session, user);
        changed = true;
      }
      // Else the route read the user again, whose password another device has
      // changed meanwhile: the next request ends the session.
    }
    // A request of this device that is still running would save the old entry
    // back. After a login or `logoutOtherDevices` the id is new already.
    if (changed && session.id == id) {
      await session.migrate(destroy: true);
    }
    return response;
  }

  Future<Never> _end(
    Request request,
    Session session,
    SessionGuard<Authenticatable> guard,
    List<SessionGuard<Authenticatable>> guards,
  ) async {
    for (final each in guards) {
      request.attributes[each._loggedOutAttribute] = true;
      each.forgetUser();
    }
    // A read-only one is left to the next page. One that has moved belongs to
    // the request that moved it, and so does the remember cookie.
    if (!session.isReadOnly &&
        await session.endHere() &&
        request.cookie(guard.recallerName) != null) {
      session.queuedCookies[guard.recallerName] = (null, null);
    }
    throw AuthenticationException(
      guards: [guard.name],
      redirectTo: guestRedirectFor(request),
    );
  }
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
