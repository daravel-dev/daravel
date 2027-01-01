import 'dart:async';

import 'package:meta/meta.dart';

import '../database/orm/keys.dart';
import '../database/orm/model.dart';
import '../database/orm/model_definition.dart';
import '../database/orm/model_query.dart';
import '../database/orm/relations.dart';
import '../foundation/container.dart';
import '../foundation/plain_spelling.dart';
import '../http/expected_answer.dart';
import '../http/http_exceptions.dart';
import '../http/middleware.dart' show guestRedirectFor;
import '../http/request.dart';
import '../http/response.dart';
import 'hashing.dart';

/// Something that can be authenticated (Laravel `Authenticatable`).
abstract interface class Authenticatable {
  /// Primary identifier (stored in tokens and sessions).
  Object get authIdentifier;

  /// Column name of [authIdentifier] (`id`).
  String get authIdentifierName;

  /// Hashed password, or `null` for password-less accounts.
  String? get authPassword;

  /// Column name of [authPassword] (`password`).
  String get authPasswordName;

  /// "Remember me" token (session guard, T2).
  String? get rememberToken;
}

/// Default [Authenticatable] implementation for models:
///
/// ```dart
/// final class User extends Model with AuthenticatableModel { ... }
/// ```
base mixin AuthenticatableModel on Model implements Authenticatable {
  @override
  Object get authIdentifier {
    final id = key;
    if (id == null) {
      throw StateError(
        'Model [$table] has no primary key value; save it before using it '
        'as an authenticated user.',
      );
    }
    return id;
  }

  @override
  String get authIdentifierName => modelDefinition.primaryKey;

  @override
  String? get authPassword => attributes[authPasswordName] as String?;

  @override
  String get authPasswordName => 'password';

  @override
  String? get rememberToken => attributes['remember_token'] as String?;
}

/// Loads users for guards (Laravel `UserProvider`).
abstract interface class UserProvider<T extends Authenticatable> {
  /// The user with primary key [id], or null.
  Future<T?> retrieveById(Object id);

  /// Looks a user up by every credential except password-like keys.
  Future<T?> retrieveByCredentials(Map<String, Object?> credentials);

  /// Verifies the password credential against the stored hash.
  Future<bool> validateCredentials(T user, Map<String, Object?> credentials);

  /// The user with [id] whose remember token is [token], or null.
  Future<T?> retrieveByToken(Object id, String token);

  /// Stores a new remember [token] for [user].
  Future<void> updateRememberToken(T user, String token);

  /// Rehashes the password when the configured driver/cost changed
  /// (Laravel 11 `rehashPasswordIfRequired`).
  Future<void> rehashPasswordIfRequired(
    T user,
    Map<String, Object?> credentials, {
    bool force = false,
  });

  /// Polymorphic class name stored in `personal_access_tokens.tokenable_type`
  /// (`App\Models\User` when coexisting with a Laravel database).
  String get morphClass;
}

/// [UserProvider] backed by an ORM model definition.
///
/// `T` must be the model class and implement [Authenticatable] (use the
/// [AuthenticatableModel] mixin).
final class ModelUserProvider<T extends Authenticatable>
    implements UserProvider<T> {
  /// Users of the model of a definition, checking passwords with the hash
  /// manager.
  ModelUserProvider(
    this.definition, {
    this._hasher,
    this._morphClass,
    this.passwordKey = 'password',
  });

  /// The user model's definition.
  final ModelDefinition<Model> definition;
  final HashManager? _hasher;
  final String? _morphClass;

  /// Credential key holding the plain password. [retrieveByCredentials]
  /// leaves it out of the lookup, whatever its name.
  final String passwordKey;

  /// The hash manager checking passwords.
  HashManager get hasher => _hasher ?? Container.current.make<HashManager>();

  @override
  String get morphClass => _morphClass ?? Relation.morphClassOf(definition);

  /// The user with the key [id], which is asked for as what the model's
  /// keys are: a text where they are texts (`0007` is another user than
  /// `7`), a number where they are numbers.
  @override
  Future<T?> retrieveById(Object id) async =>
      await definition.query().find(switch (definition.keyType) {
        KeyType.uuid || KeyType.ulid || KeyType.string => '$id',
        KeyType.autoInt ||
        KeyType.manualInt => id is String ? int.tryParse(id) ?? id : id,
      }) as T?;

  /// The user matching every credential except the one named by
  /// [passwordKey] and, as in Laravel, those whose name contains
  /// `password`; a list is matched with `whereIn`. Null without any other
  /// credential.
  ///
  /// A text finds the user who is stored with it, whatever its case, its
  /// accents and the blanks around it when the database looks past them, as
  /// MySQL does: every spelling that a rate limiter counts as the same one
  /// (`RateLimiter.storeKey`). A date is found in the forms that begin with
  /// its year too (`1990-05-07`, `1990/5/7`, with a time as
  /// [DateTime.toIso8601String] writes it or as the database does), and a
  /// number in a column of decimals without the zeros behind the point. By
  /// any other text that the database takes for the stored one there is no
  /// user (a UUID without its hyphens, say). The user is asked for once, and
  /// once more for each credential in a column that the user's row does not
  /// show, such as one of a table that a global scope joins.
  @override
  Future<T?> retrieveByCredentials(Map<String, Object?> credentials) async {
    final asked = <String, Object?>{
      for (final MapEntry(:key, :value) in credentials.entries)
        if (key != passwordKey && !key.contains('password')) key: value,
    };
    if (asked.isEmpty) {
      return null;
    }
    final user = await _found(asked).first();
    return user != null && await _isStoredWith(asked, user) ? user as T : null;
  }

  /// Whom the database finds by [credentials].
  ModelQuery<Model> _found(Map<String, Object?> credentials) {
    final query = definition.query();
    for (final MapEntry(:key, :value) in credentials.entries) {
      if (value is List<Object?>) {
        query.whereIn(key, value);
      } else {
        query.where(key, value);
      }
    }
    return query;
  }

  /// Whether [user], whom the database found by [credentials], is stored
  /// with them, but for what a plain spelling leaves out.
  Future<bool> _isStoredWith(
    Map<String, Object?> credentials,
    Model user,
  ) async {
    final rows = definition.query().prepared();
    for (final MapEntry(:key, :value) in credentials.entries) {
      final typed = value is List<Object?> ? value : [value];
      bool isIt(Object? stored) =>
          typed.any((typed) => _sameSpelling(typed, stored));
      final name = key.substring(key.lastIndexOf('.') + 1);
      if (user.original.containsKey(name) &&
          rows.showsColumn(name == key ? '${definition.table}.$key' : key) &&
          isIt(user.original[name])) {
        continue;
      }
      // What the query compared need not be what the user has under that
      // name: a column of a table that a scope joins, one that it selects
      // under another name, a value inside of a JSON column.
      final compared = await _found(credentials)
          .whereKey(user.keyForSaveQuery)
          .prepared()
          .reorder()
          .select([key])
          .pluck(key);
      if (!(compared as List<Object?>).any(isIt)) {
        return false;
      }
    }
    return true;
  }

  /// Whether [typed] is [stored], but for what a plain spelling leaves out;
  /// what is neither a text nor a number is what the database says, but for
  /// a truth value, which MySQL compares with a text as the number 1 or 0.
  static bool _sameSpelling(Object? typed, Object? stored) {
    if (typed is bool && stored is String) {
      return _withoutZeros(plainSpelling(stored)) == (typed ? '1' : '0');
    }
    final a = _spelling(typed);
    if (a == null) {
      return true;
    }
    final b = _spelling(stored);
    if (b == null) {
      return stored != null;
    }
    return a == b || a == _withoutZeros(b) || _isSameTime(a, b);
  }

  static final RegExp _decimal = RegExp(r'^-?[0-9]+\.[0-9]+$');

  /// [number] without the zeros that a column of decimals has behind the
  /// point.
  static String _withoutZeros(String number) {
    if (!_decimal.hasMatch(number)) {
      return number;
    }
    var end = number.length;
    while (number.codeUnitAt(end - 1) == 0x30) {
      end--;
    }
    return number.substring(0, number[end - 1] == '.' ? end - 1 : end);
  }

  /// A day in the forms that clients send, from the year on, alone or with a
  /// time, as a database writes that or ISO 8601; in plain spelling.
  static final RegExp _time = RegExp(
    r'^([0-9]{4})([-/.]?)([0-9]{1,2})\2([0-9]{1,2})'
    r'(?:[t ]([0-9]{1,2}):([0-9]{1,2})(?::([0-9]{1,2})(?:\.([0-9]{1,9}))?)?'
    r'(?:z|\+0{1,2}:0{1,2})?)?$',
  );

  static bool _isSameTime(String typed, String stored) {
    final one = _time.firstMatch(typed);
    final other = one == null ? null : _time.firstMatch(stored);
    // A database writes a day with its hyphens. Six to eight digits alone are
    // a number, which it finds by anything that begins with them.
    if (one == null || other == null || other[2] != '-') {
      return false;
    }
    int part(RegExpMatch time, int group) => int.parse(
      group == 8 ? (time[8] ?? '').padRight(9, '0') : time[group] ?? '0',
    );
    return const [
      1, 3, 4, 5, 6, 7, 8, //
    ].every((group) => part(one, group) == part(other, group));
  }

  /// The plain spelling of a text or a number; null for any other value.
  static String? _spelling(Object? value) => switch (value) {
    final String text => plainSpelling(text),
    final double number
        when number.isFinite && number == number.truncateToDouble() =>
      '${number.toInt()}',
    num() || BigInt() => plainSpelling('$value'),
    _ => null,
  };

  /// Whether the credential named by [passwordKey] is the user's password.
  /// Every answer costs one password check: without a password to check, or
  /// a stored hash the hasher checks, the check runs against a dummy hash
  /// and the answer is `false` ([HashManager.checkLogin]).
  @override
  Future<bool> validateCredentials(T user, Map<String, Object?> credentials) =>
      hasher.checkLogin(credentials[passwordKey], user.authPassword);

  @override
  Future<T?> retrieveByToken(Object id, String token) async {
    final user = await retrieveById(id);
    final stored = user?.rememberToken;
    if (user == null || stored == null || stored.isEmpty) {
      return null;
    }
    return constantTimeEquals(stored, token) ? user : null;
  }

  @override
  Future<void> updateRememberToken(T user, String token) async {
    final model = user as Model;
    model.forceFill(<String, Object?>{'remember_token': token});
    // Not a change of the user, for whom `updated_at` stays, as in Laravel.
    await model.saveUntouched();
  }

  @override
  Future<void> rehashPasswordIfRequired(
    T user,
    Map<String, Object?> credentials, {
    bool force = false,
  }) async {
    final plain = credentials[passwordKey];
    final hashed = user.authPassword;
    if (plain is! String || hashed == null) {
      return;
    }
    if (!force && !hasher.needsRehash(hashed)) {
      return;
    }
    final hash = <String, Object?>{
      user.authPasswordName: await hasher.make(plain),
    };
    final model = user as Model;
    if (!model.exists) {
      model.forceFill(hash);
      await model.save();
      return;
    }
    // Hashing took a while, and the user may have got another password
    // meanwhile, which this one must not replace: their row is held while it
    // is compared and written. As with every save, without the scopes of the
    // model, whose joins could not be held.
    final row = definition.query().withoutGlobalScopes().whereKey(
      model.keyForSaveQuery,
    );
    final now = await row.database.transaction(() async {
      final stored = await row.lockForUpdate().first() as T?;
      if (stored?.authPassword == hashed && user.authPassword == hashed) {
        model.forceFill(hash);
        await model.save();
        return null;
      }
      return stored?.authPassword;
    }, connection: definition.connection);
    // Another login with this password has stored its hash first. The session
    // of this one is made with the hash of [user], and has to fit the stored.
    if (now != null &&
        now != hashed &&
        await hasher.checkLogin(plain, now) &&
        !model.isDirty()) {
      model
        ..forceFill(<String, Object?>{user.authPasswordName: now})
        ..syncOriginal();
    }
  }
}

/// Resolves the user for a request (Laravel `Guard`).
abstract interface class Guard<T extends Authenticatable> {
  /// The guard's name.
  String get name;

  /// The user provider, when the guard has one.
  UserProvider<T>? get provider;

  /// The authenticated user, cached for the current request/scope.
  Future<T?> user();

  /// The authenticated user's id, or null.
  Future<Object?> id();

  /// Whether a user is authenticated.
  Future<bool> check();

  /// Whether the request is a guest's.
  Future<bool> guest();

  /// Validates credentials without logging the user in.
  Future<bool> validate(Map<String, Object?> credentials);

  /// Sets the user for the current request/scope (tests, `once`). A guard
  /// that keeps a token forgets the one it authenticated another user with,
  /// so the token stays with the user it authenticated; the tokens of other
  /// guards stay. Two users are the same only when they are one object, or
  /// are of one runtime type with equal `authIdentifier`s (a model without
  /// a primary key is the same user as itself only).
  void setUser(T user);

  /// Clears the cached user for the current request/scope, and the token
  /// this guard authenticated with: the users and tokens of other guards
  /// stay.
  void forgetUser();
}

/// A guard that also persists login state (session guard, T2).
abstract interface class StatefulGuard<T extends Authenticatable>
    implements Guard<T> {
  /// Logs in the user of the credentials when they are valid; returns
  /// whether they were.
  Future<bool> attempt(
    Map<String, Object?> credentials, {
    bool remember = false,
  });

  /// Logs [user] in; [remember] keeps them logged in past the session.
  Future<void> login(T user, {bool remember = false});

  /// Logs the user out.
  Future<void> logout();
}

/// 401 — no authenticated user for the attempted guards.
final class AuthenticationException extends HttpException {
  /// A 401 for [guards]; [redirectTo] sends a browser to the login page.
  const AuthenticationException({
    String message = 'Unauthenticated.',
    this.guards = const <String>[],
    this.redirectTo,
  }) : super(401, message);

  /// The guards that were tried.
  final List<String> guards;

  /// Where a browser is redirected, when it is one. The `auth` middleware
  /// sets it for a request that does not expect JSON (see
  /// `guestRedirectFor`); without it, the default renderer still sends such
  /// a request to the target of `redirectGuestsTo` or the route named
  /// `login`.
  final String? redirectTo;

  /// Laravel's `Handler::unauthenticated` writes compact JSON.
  @override
  bool get prettyJson => false;

  /// Laravel's `Handler::unauthenticated`: a request that does not expect
  /// JSON goes to the login page ([guestRedirectFor]), as
  /// `redirect()->guest()` sends it; `null` (the 401) otherwise. htmx would
  /// follow a 302 and swap the login page into its target: it gets the 401
  /// with `HX-Redirect`, which sends the whole page there.
  @override
  Response? render(Request request) {
    final target = guestRedirectFor(request, redirectTo: redirectTo);
    if (target == null) {
      return null;
    }
    return request.headers.first('hx-request') == 'true'
        ? Response.json(
            <String, Object?>{'message': message},
            status: 401,
            headers: <String, String>{...headers, 'hx-redirect': target},
          )
        : Response.redirect(target);
  }
}

/// 403 — the user may not perform the ability (`Gate.authorize`) — or the
/// status that the policy gave.
final class AuthorizationException extends HttpException
    implements ExpectedAnswer {
  /// A 403 with a message.
  const AuthorizationException([
    String message = 'This action is unauthorized.',
    this.code,
  ]) : hasStatus = false,
       super(403, message);

  /// A denial answered with [status] (`AuthorizationException::withStatus`).
  /// Without a [message] it says what the status is called (`Not Found`), as
  /// Laravel's `Handler::prepareException` does. A [status] outside 400 to
  /// 599 is an [ArgumentError].
  AuthorizationException.withStatus(int status, [String? message, this.code])
    : hasStatus = true,
      super(
        RangeError.checkValueInInterval(status, 400, 599, 'status'),
        message == null || message.isEmpty
            ? reasonPhrases[status] ??
                  'Whoops, looks like something went wrong.'
            : message,
      );

  /// Whether the status was given, and is not the 403 of any denial.
  final bool hasStatus;

  /// Application-defined code from `AuthResponse.deny(message, code)`.
  final Object? code;
}

/// Per-scope authentication state: resolved users per guard, the active
/// guard chosen by `auth:a,b` middleware and the token each guard
/// authenticated with.
final class AuthState {
  /// The user resolved by each guard, null for none.
  final Map<String, Authenticatable?> users = <String, Authenticatable?>{};

  /// The guards already asked.
  final Set<String> resolved = <String>{};

  /// The guard that authenticated the request.
  String? activeGuard;

  /// What is kept of each guard, as a list: a request has one, seldom two.
  _Kept? _kept;

  /// What is kept of [guard]; null for nothing yet.
  _Kept? _keptOf(String guard) {
    for (var kept = _kept; kept != null; kept = kept.next) {
      if (kept.guard == guard) {
        return kept;
      }
    }
    return null;
  }

  /// [_keptOf], and a place for it when there is none.
  _Kept _placeOf(String guard) =>
      _keptOf(guard) ?? (_kept = _Kept(guard, _kept));

  /// Forgets the token of [guard] when [forget] says so for the resolve that
  /// was running where it was kept.
  void _forgetWhere(String guard, bool Function(_Resolving? by) forget) {
    final kept = _keptOf(guard);
    if (kept?.token != null && forget(kept!.tokenBy)) {
      kept
        ..token = null
        ..tokenBy = null;
    }
  }

  /// The token the guard named [guard] authenticated with (a
  /// `PersonalAccessToken`, `JwtClaims`, or what a guard of your own
  /// keeps), or null. Each guard has a token of its own: a guard that did
  /// not authenticate, or did so without a token, has none, whatever
  /// another guard holds.
  Object? tokenOf(String guard) => _keptOf(guard)?.token;

  /// Keeps [token] as the one the guard named [guard] authenticated with;
  /// null forgets it. A guard calls this with its own name, and reads the
  /// token back with [tokenOf].
  void setToken(String guard, Object? token) {
    if (token == null && _keptOf(guard) == null) {
      return;
    }
    _placeOf(guard)
      ..token = token
      ..tokenBy = token == null ? null : _Resolving.current(this);
  }
}

/// What an [AuthState] keeps of one guard beside its user.
final class _Kept {
  _Kept(this.guard, this.next);

  /// The guard's name.
  final String guard;

  /// That of the guard before this one.
  final _Kept? next;

  /// The token it authenticated with.
  Object? token;

  /// The resolve, innermost, that was running where [token] was kept; null
  /// for a token kept outside every resolve.
  _Resolving? tokenBy;

  /// The user set on it ([RequestGuard.setUser]) by code running inside no
  /// resolve of it: a resolve in flight leaves that user, for as long as it is
  /// the very object the guard holds.
  Authenticatable? set;

  /// The resolve whose answer it holds; null for a user who was set.
  _Resolving? answeredBy;
}

/// Base for guards that resolve the user from the current [Request]:
/// caches per scope, so the calls within one request that come after the
/// first answer ask the database nothing. Calls that are made at once, before
/// there is an answer, each resolve the user.
abstract base class RequestGuard<T extends Authenticatable>
    implements Guard<T> {
  /// A guard [name] reading the user from the request.
  RequestGuard({required this.name, this.provider});

  @override
  final String name;

  @override
  final UserProvider<T>? provider;

  /// Resolves the user for [request] (`null` when unauthenticated).
  ///
  /// What it returns is the guard's user for the request, also when it
  /// asked a guard of the same [name] inside (a guard it wraps) and that
  /// guard authenticated the request, or set a user on itself ([setUser])
  /// inside. A token it keeps itself ([AuthState.setToken]) is the token of
  /// the user it returns, unless a [setUser] after it replaced a user and
  /// forgot the token, as [setUser] always does, or a guard it asked and
  /// did not wait for kept one of its own afterwards; the token a guard it
  /// asked kept stays only when the user returned is that guard's.
  ///
  /// One thing takes the place of the answer: a user set on the guard
  /// ([setUser]) by code running beside the resolve, for as long as the
  /// guard holds that very object. Of two resolves running side by side,
  /// the answer given last is the guard's. A guard asked inside a resolve
  /// of its name that returned without waiting for it is left behind, and
  /// so is a guard that one asks: what they resolve is not kept, and they
  /// answer with what the request holds by then. Code that asks a wrapped
  /// guard directly, beside the guard that wraps it, is not held by the
  /// wrapper: the two share the user of their name.
  ///
  /// When it throws, the guard has no answer, and whoever asks again asks
  /// anew: a user that a guard it wraps has found is not kept.
  Future<T?> resolveUser(Request request);

  /// The user that [state] holds under the [name] of this guard. One of
  /// another kind than the guard's own, set by a guard of the same name, is
  /// a [TypeError], for whoever asks.
  @internal
  T? heldIn(AuthState state) => state.users[name] as T?;

  @override
  Future<T?> user() async {
    final state = AuthScope.state();
    if (state.resolved.contains(name)) {
      return heldIn(state);
    }
    final request = AuthScope.request();
    // The zone marks what runs inside this resolve: a guard of the same
    // name it asks (one it wraps) and a setUser there are part of its
    // answer; what runs beside it is not.
    final resolve = _Resolving.start(state, name);
    final T? user;
    try {
      user = request == null
          ? null
          : await runZoned(
              () => resolveUser(request),
              zoneValues: {_Resolving.key: resolve},
            );
    } on Object {
      resolve.done = true;
      // No answer: what a guard asked inside has kept is none of this one's
      // either, or whoever asks again would get a user it did not accept. The
      // answer of a resolve beside this one stays.
      final kept = state._keptOf(name);
      final by = kept?.answeredBy;
      if (!resolve.orphan &&
          kept?.set == null &&
          (by == null || by.within(resolve))) {
        state.users.remove(name);
        state.resolved.remove(name);
      }
      state._forgetWhere(name, (by) => by != null && by.within(resolve));
      rethrow;
    }
    resolve.done = true;
    final answered = state.resolved.contains(name);
    final held = answered ? state.users[name] : null;
    final same = user != null && held != null && _sameUser(held, user);
    bool inside(_Resolving? by) => by != null && by.within(resolve);
    if (resolve.orphan) {
      // The guard that asked this one inside its resolve has answered
      // without waiting: this answer is nobody's. It is not kept, and a
      // token kept for it goes unless the request's user is the same one.
      if (!same) {
        state._forgetWhere(name, inside);
      }
      return held is T ? held : null;
    }
    if (held is T && identical(state._keptOf(name)?.set, held)) {
      // A user set (setUser) beside this resolve stays; a token kept inside
      // the resolve goes unless it is that user's.
      if (!same) {
        state._forgetWhere(name, inside);
      }
      return held;
    }
    // This guard's answer stands, as the last one given. A token stays with
    // the user it was kept for: this resolve's own with its answer, one a
    // guard asked inside it kept, or one kept before, with the same user.
    state._forgetWhere(
      name,
      (by) => identical(by, resolve)
          ? user == null
          : inside(by)
          ? !same
          : held != null && !same,
    );
    state.users[name] = user;
    state.resolved.add(name);
    state._placeOf(name)
      ..set = null
      ..answeredBy = resolve;
    return user;
  }

  @override
  Future<Object?> id() async => (await user())?.authIdentifier;

  @override
  Future<bool> check() async => await user() != null;

  @override
  Future<bool> guest() async => await user() == null;

  @override
  Future<bool> validate(Map<String, Object?> credentials) async {
    final found = await provider?.retrieveByCredentials(credentials);
    if (found == null) {
      await equalizeLoginTiming(credentials, provider: provider);
      return false;
    }
    return provider!.validateCredentials(found, credentials);
  }

  /// Sets the user of this guard for the current request/scope. When the
  /// guard holds another user, it forgets the token it authenticated that
  /// user with, as [forgetUser] does: `currentAccessToken()`, `tokenCan`,
  /// `revokeCurrent`, `claims()` and `invalidate()` answer as without a
  /// token for [user].
  ///
  /// The user held and [user] are the same user only when they are one
  /// object, or are of one runtime type with equal `authIdentifier`s; a
  /// model without a primary key is the same user as itself only (its id is
  /// not read). The same user again keeps the token, and so does a guard
  /// that holds no user yet. The tokens of other guards stay.
  @override
  void setUser(T user) {
    final state = AuthScope.state();
    final previous = state.users[name];
    if (previous != null && !_sameUser(previous, user)) {
      state.setToken(name, null);
    }
    state.users[name] = user;
    state.resolved.add(name);
    state._placeOf(name)
      ..answeredBy = null
      ..set = _Resolving.of(state, name) == null ? user : null;
  }

  @override
  void forgetUser() {
    final state = AuthScope.state();
    state.users.remove(name);
    state.resolved.remove(name);
    state._keptOf(name)
      ?..set = null
      ..answeredBy = null;
    state.setToken(name, null);
  }
}

/// One resolve of the guard named [name] in [state], kept in the zone its
/// resolver runs in: what that code does to the guard's user and token is
/// part of the guard's own answer, and what runs beside it is not.
final class _Resolving {
  _Resolving._(this.state, this.name, this.outer, this.asker);

  /// A resolve of [name] in [state] that starts in the current zone.
  factory _Resolving.start(AuthState state, String name) => _Resolving._(
    state,
    name,
    Zone.current[key] as _Resolving?,
    of(state, name),
  );

  final AuthState state;
  final String name;

  /// The resolve this one runs inside, if any (of any guard and scope).
  final _Resolving? outer;

  /// The resolve of the same guard and scope that was still running
  /// around this one when it started: the guard that asked this one
  /// inside its own resolve.
  final _Resolving? asker;

  /// Whether the resolver has returned: code still running in its zone
  /// afterwards (a timer, a future nobody awaited) is beside the guard.
  bool done = false;

  static final Object key = Object();

  /// The innermost resolve of [state] around the current code that has not
  /// returned.
  static _Resolving? current(AuthState state) => of(state, null);

  /// [current], of the guard called [name] where that is not null.
  static _Resolving? of(AuthState state, String? name) {
    for (
      var resolve = Zone.current[key] as _Resolving?;
      resolve != null;
      resolve = resolve.outer
    ) {
      if (!resolve.done &&
          identical(resolve.state, state) &&
          (name == null || resolve.name == name)) {
        return resolve;
      }
    }
    return null;
  }

  /// Whether this resolve is [other] or runs inside it.
  bool within(_Resolving other) {
    for (_Resolving? resolve = this; resolve != null; resolve = resolve.outer) {
      if (identical(resolve, other)) {
        return true;
      }
    }
    return false;
  }

  /// Whether the resolve that asked this one ([asker]) has returned
  /// already, or was itself left behind: nobody waits for this answer.
  bool get orphan {
    for (var resolve = asker; resolve != null; resolve = resolve.asker) {
      if (resolve.done) {
        return true;
      }
    }
    return false;
  }
}

/// Whether [a] and [b] are the same user: one object, or two of one runtime
/// type with equal `authIdentifier`s. A model without a primary key is no
/// other object's user, and its id (which would throw) is not read.
bool _sameUser(Authenticatable a, Authenticatable b) {
  if (identical(a, b)) {
    return true;
  }
  if (a.runtimeType != b.runtimeType) {
    return false;
  }
  if (_withoutKey(a) || _withoutKey(b)) {
    return false;
  }
  return a.authIdentifier == b.authIdentifier;
}

/// Whether [user] is a model without a primary key (not saved yet).
bool _withoutKey(Authenticatable user) => switch (user) {
  Model(key: null) => true,
  _ => false,
};

/// A guard driven by a closure (`Auth.viaRequest`).
final class ClosureGuard<T extends Authenticatable> extends RequestGuard<T> {
  /// A guard [name] whose user [resolver] reads from the request
  /// (`Auth::viaRequest`).
  ClosureGuard({required super.name, required this.resolver, super.provider});

  /// Reads the user from the request; null for a guest.
  final FutureOr<T?> Function(Request request) resolver;

  @override
  Future<T?> resolveUser(Request request) async => resolver(request);
}

/// Access to the active request scope for guards.
abstract final class AuthScope {
  /// The current request, when running inside the HTTP kernel.
  static Request? request() => _scope()?.get<Request>();

  /// Auth state of the active scope (request, job, command, test).
  static AuthState state() {
    final scope = _scope();
    if (scope == null) {
      throw StateError(
        'Auth requires an active scope. Call it inside a request handler, '
        'or wrap test code in `app.run(() async { ... })`.',
      );
    }
    final known = scope.get<AuthState>();
    if (known != null) {
      return known;
    }
    final state = AuthState();
    scope.put<AuthState>(state);
    return state;
  }

  static Scope? _scope() => Scope.current;
}

/// When no user matched [credentials], checks their password against a
/// dummy hash, so a failed login takes the time of a password check whether
/// or not the account exists (user enumeration mitigation, BLUEPRINT_V2
/// §9.2 item 9).
///
/// With a [ModelUserProvider] as [provider] the check always runs, on the
/// provider's hasher and with the credential named by its `passwordKey` (an
/// absent one, or one that is not a string, is checked as the empty
/// string): that provider checks a password for every user it finds.
///
/// With another provider, or none, the check runs only when a credential
/// whose name contains `password` is a string, on the container's
/// [HashManager]: a provider that does not hash (a one-time code, an API
/// key) and is sent no such credential answers a found user without a
/// password check, and so does a miss. A custom provider that does hash
/// keeps its failed logins alike by answering `validateCredentials` through
/// [HashManager.checkLogin] of the container's manager, with the password
/// in a credential whose name contains `password`: a miss is checked on the
/// container's manager, so a provider that hashes with a manager of its own
/// has a miss cost what the container's configuration costs, not its own.
Future<void> equalizeLoginTiming(
  Map<String, Object?> credentials, {
  UserProvider<Authenticatable>? provider,
}) async {
  if (provider is ModelUserProvider<Authenticatable>) {
    final plain = credentials[provider.passwordKey];
    await provider.hasher.checkAgainstDummy(plain is String ? plain : '');
    return;
  }
  String? plain;
  for (final entry in credentials.entries) {
    final value = entry.value;
    if (entry.key.contains('password') && value is String) {
      plain = value;
      break;
    }
  }
  if (plain == null) {
    return;
  }
  final HashManager hasher;
  try {
    hasher = Container.current.make<HashManager>();
  } on Object {
    return; // No hashing configured (custom providers).
  }
  await hasher.checkAgainstDummy(plain);
}
