import 'dart:async';

import '../foundation/container.dart';
import '../http/middleware.dart';
import '../http/request.dart';
import '../http/response.dart';
import 'contracts.dart';

/// An ability name with the compiler's help: `Abilities.updatePost`, which
/// `dartisan names:sync` writes from the gate. It is the name itself
/// (`implements String`), so it goes wherever an ability name goes
/// (`Gate.allows(Abilities.updatePost, [post])`, `Mw.can(...)`).
extension type const Ability(String name) implements String {}

/// Ability callback: returns `bool`, [AuthResponse] or `null` (= no opinion
/// in `before`/`after` hooks, deny in abilities).
typedef GateCallback = FutureOr<Object?> Function(
  Authenticatable? user,
  List<Object?> args,
);

/// `before` hook: a non-null result short-circuits the check.
typedef GateBeforeHook = FutureOr<Object?> Function(
  Authenticatable? user,
  String ability,
  List<Object?> args,
);

/// `after` hook: sees every result. It allows only where nothing else
/// answered: the ability is not defined, or its callback, the policy and the
/// `before` hooks returned null. A denial of its own counts there and where
/// the action was allowed (Laravel ignores it there). It never replaces a
/// denial.
typedef GateAfterHook = FutureOr<Object?> Function(
  Authenticatable? user,
  String ability,
  AuthResponse result,
  List<Object?> args,
);

/// Result of an authorization check with an optional message and code.
final class AuthResponse {
  /// Allowed, with an optional [message].
  const AuthResponse.allow([this.message])
    : allowed = true,
      code = null,
      status = null;

  /// Denied, with a message and code for the 403.
  const AuthResponse.deny([
    this.message = 'This action is unauthorized.',
    this.code,
  ]) : allowed = false,
       status = null;

  /// Denied, and answered with [status] in place of 403
  /// (`Response::denyWithStatus`). Without a [message] the answer says what
  /// the status is called. A [status] outside 400 to 599 is an
  /// [ArgumentError].
  AuthResponse.denyWithStatus(int status, [this.message, this.code])
    : allowed = false,
      status = RangeError.checkValueInInterval(status, 400, 599, 'status');

  /// Denied, and answered with a 404 (`Response::denyAsNotFound`), so that
  /// the status does not tell a stranger that the row exists.
  const AuthResponse.denyAsNotFound([this.message, this.code])
    : allowed = false,
      status = 404;

  /// Whether the action is allowed.
  final bool allowed;

  /// The message of the answer, shown in a 403 (or in one of [status]).
  final String? message;

  /// An application code of the denial.
  final Object? code;

  /// The HTTP status of the denial, `null` for the 403.
  final int? status;

  /// Whether the action is denied.
  bool get denied => !allowed;

  /// Throws [AuthorizationException] when denied.
  void authorize() {
    if (!allowed) {
      throw switch (status) {
        final status? => AuthorizationException.withStatus(
          status,
          message,
          code,
        ),
        null => AuthorizationException(
          message ?? 'This action is unauthorized.',
          code,
        ),
      };
    }
  }

  /// Coerces a callback result into a response.
  static AuthResponse from(Object? result) => switch (result) {
    AuthResponse() => result,
    true => const AuthResponse.allow(),
    _ => const AuthResponse.deny(),
  };
}

/// Groups authorization logic for one model type (Laravel `Policy`).
///
/// Methods default to no opinion, which denies unless an `after` hook of the
/// gate allows; override the ones you need and add custom
/// abilities through [extra].
abstract class Policy<T extends Object> {
  /// Policies are usually const.
  const Policy();

  /// Runs before every ability; return `true`/`false`/[AuthResponse] to
  /// short-circuit or `null` to continue.
  FutureOr<Object?> before(Authenticatable? user, String ability) => null;

  /// Whether [user] may list models (`viewAny`).
  FutureOr<Object?> viewAny(Authenticatable? user) => null;

  /// Whether [user] may view [model].
  FutureOr<Object?> view(Authenticatable? user, T model) => null;

  /// Whether [user] may create models.
  FutureOr<Object?> create(Authenticatable? user) => null;

  /// Whether [user] may update [model].
  FutureOr<Object?> update(Authenticatable? user, T model) => null;

  /// Whether [user] may delete [model].
  FutureOr<Object?> delete(Authenticatable? user, T model) => null;

  /// Whether [user] may restore the soft deleted [model].
  FutureOr<Object?> restore(Authenticatable? user, T model) => null;

  /// Whether [user] may delete [model] for good.
  FutureOr<Object?> forceDelete(Authenticatable? user, T model) => null;

  /// Non-standard abilities keyed by name.
  Map<String, GateCallback> get extra => const <String, GateCallback>{};

  /// Dispatches [ability] to the matching method. [args] starts with the
  /// model (or is empty for `viewAny`/`create`).
  FutureOr<Object?> dispatch(
    Authenticatable? user,
    String ability,
    List<Object?> args,
  ) {
    final model = args.isEmpty ? null : args.first;
    switch (ability) {
      case 'viewAny':
        return viewAny(user);
      case 'create':
        return create(user);
      case 'view' || 'update' || 'delete' || 'restore' || 'forceDelete':
        if (model is! T) {
          return false;
        }
        return switch (ability) {
          'view' => view(user, model),
          'update' => update(user, model),
          'delete' => delete(user, model),
          'restore' => restore(user, model),
          _ => forceDelete(user, model),
        };
      default:
        final callback = extra[ability];
        return callback == null ? false : callback(user, args);
    }
  }

  /// Whether the policy handles [ability].
  bool handles(String ability) =>
      const <String>{
        'viewAny',
        'view',
        'create',
        'update',
        'delete',
        'restore',
        'forceDelete',
      }.contains(ability) ||
      extra.containsKey(ability);
}

final class _PolicyEntry {
  const _PolicyEntry(this.type, this.matches, this.policy);

  final Type type;
  final bool Function(Object instance) matches;
  final Policy<Object> policy;
}

/// A before hook, with what it reads when a check is asked for.
final class _BeforeHook {
  const _BeforeHook(this.capture, this.run);

  final Object? Function()? capture;
  final FutureOr<Object?> Function(
    Authenticatable? user,
    String ability,
    List<Object?> args,
    Object? captured,
  )
  run;
}

/// Ability registry and checker (Laravel `Gate`). One instance per
/// application; [forUser] yields a view bound to a specific user.
final class AuthorizationGate {
  /// A gate checking the user the resolver returns (the request's by
  /// default).
  AuthorizationGate({this._userResolver})
    : _boundUser = null,
      _isBound = false,
      _abilities = <String, GateCallback>{},
      _policies = <_PolicyEntry>[],
      _before = <_BeforeHook>[],
      _after = <GateAfterHook>[];

  AuthorizationGate._bound(AuthorizationGate parent, this._boundUser)
    : _userResolver = null,
      _abilities = parent._abilities,
      _policies = parent._policies,
      _before = parent._before,
      _after = parent._after,
      _isBound = true;

  final Future<Authenticatable?> Function()? _userResolver;
  final Authenticatable? _boundUser;
  final bool _isBound;
  final Map<String, GateCallback> _abilities;
  final List<_PolicyEntry> _policies;
  final List<_BeforeHook> _before;
  final List<GateAfterHook> _after;

  /// Registers an ability.
  void define(String ability, GateCallback callback) =>
      _abilities[ability] = callback;

  /// Registers [policy] for instances (and the [Type]) of `T`. The first
  /// policy whose type matches an instance (`is` check) wins, so register
  /// subclasses before their parents.
  void policy<T extends Object>(Policy<T> policy) =>
      _policies.add(_PolicyEntry(T, (o) => o is T, policy));

  /// Runs [hook] before every check; a non-null result decides it
  /// (`Gate::before`).
  void before(GateBeforeHook hook) => _before.add(
    _BeforeHook(null, (user, ability, args, _) => hook(user, ability, args)),
  );

  /// Runs [hook] before every check, with what [capture] read when the
  /// check was asked for: synchronously, in `allows`, `denies`, `inspect`
  /// or `authorize` (once in `check`, `any` and `none`), before anything
  /// is awaited. The gate resolves the user first, and a value read in the
  /// hook would be whatever the caller set meanwhile (a permission team
  /// switched right after the call).
  void beforeWith<T>(
    T Function() capture,
    FutureOr<Object?> Function(
      Authenticatable? user,
      String ability,
      List<Object?> args,
      T captured,
    )
    hook,
  ) => _before.add(
    _BeforeHook(
      capture,
      (user, ability, args, captured) =>
          hook(user, ability, args, captured as T),
    ),
  );

  /// Runs [hook] after every check. It can refuse what was allowed, and
  /// allows only what nothing else decided (`Gate::after`; see
  /// [GateAfterHook]).
  void after(GateAfterHook hook) => _after.add(hook);

  /// Whether [ability] is defined.
  bool has(String ability) => _abilities.containsKey(ability);

  /// The abilities defined with [define], in definition order (read
  /// only; `dartisan names:sync` writes `Abilities.*` from them).
  Iterable<String> get abilities => _abilities.keys;

  /// Whether a policy is registered (its abilities are the policy
  /// methods: `viewAny`, `view`, `create`, `update`, `delete`, `restore`,
  /// `forceDelete`).
  bool get hasPolicies => _policies.isNotEmpty;

  /// A gate that checks abilities for [user] instead of the current user.
  AuthorizationGate forUser(Authenticatable? user) =>
      AuthorizationGate._bound(this, user);

  /// Whether the user may do [ability] with [args].
  Future<bool> allows(String ability, [List<Object?> args = const []]) async =>
      (await inspect(ability, args)).allowed;

  /// What each `beforeWith` hook reads, now ([beforeWith]).
  List<Object?> _capture() => [
    for (final hook in _before) hook.capture?.call(),
  ];

  /// Whether the user may not do [ability].
  Future<bool> denies(String ability, [List<Object?> args = const []]) async =>
      !(await allows(ability, args));

  /// Every ability allowed, to one user: who that is, is asked once.
  Future<bool> check(
    Iterable<String> abilities, [
    List<Object?> args = const [],
  ]) async {
    final captured = _capture();
    late final user = _resolveUser();
    for (final ability in abilities) {
      if (!(await _inspect(ability, args, captured, () => user)).allowed) {
        return false;
      }
    }
    return true;
  }

  /// At least one ability allowed, to one user as in [check].
  Future<bool> any(
    Iterable<String> abilities, [
    List<Object?> args = const [],
  ]) async {
    final captured = _capture();
    late final user = _resolveUser();
    for (final ability in abilities) {
      if ((await _inspect(ability, args, captured, () => user)).allowed) {
        return true;
      }
    }
    return false;
  }

  /// Whether none of the abilities is allowed.
  Future<bool> none(
    Iterable<String> abilities, [
    List<Object?> args = const [],
  ]) async => !(await any(abilities, args));

  /// Throws [AuthorizationException] when denied: a 403, or the status that
  /// the policy gave ([AuthResponse.denyAsNotFound]).
  Future<AuthResponse> authorize(
    String ability, [
    List<Object?> args = const [],
  ]) async {
    final response = await inspect(ability, args);
    response.authorize();
    return response;
  }

  /// Full result with message, code and status. An [AuthorizationException]
  /// that a policy, an ability or a hook throws is a denial.
  Future<AuthResponse> inspect(
    String ability, [
    List<Object?> args = const [],
  ]) => _inspect(ability, args, _capture(), _resolveUser);

  Future<AuthResponse> _inspect(
    String ability,
    List<Object?> args,
    List<Object?> captured,
    Future<Authenticatable?> Function() resolveUser,
  ) async {
    try {
      final user = await resolveUser();
      var result = await _raw(user, ability, args, captured);
      for (final hook in _after) {
        final after = await hook(
          user,
          ability,
          AuthResponse.from(result),
          args,
        );
        // Laravel's `$result ??= $afterResult` (Gate.php, callAfterCallbacks),
        // and a denial over what was allowed: it counted before 1.36.0, and
        // without it an upgrade would open what it closes.
        if (result == null ||
            after != null &&
                AuthResponse.from(result).allowed &&
                !AuthResponse.from(after).allowed) {
          result = after;
        }
      }
      return AuthResponse.from(result);
    } on AuthorizationException catch (e) {
      return e.hasStatus
          ? AuthResponse.denyWithStatus(e.status, e.message, e.code)
          : AuthResponse.deny(e.message, e.code);
    }
  }

  /// Finds the policy registered for [target] (an instance or a [Type]).
  Policy<Object>? policyFor(Object? target) {
    if (target == null) {
      return null;
    }
    if (target is Type) {
      for (final entry in _policies) {
        if (entry.type == target) {
          return entry.policy;
        }
      }
      return null;
    }
    for (final entry in _policies) {
      if (entry.type == target.runtimeType) {
        return entry.policy;
      }
    }
    for (final entry in _policies) {
      if (entry.matches(target)) {
        return entry.policy;
      }
    }
    return null;
  }

  Future<Object?> _raw(
    Authenticatable? user,
    String ability,
    List<Object?> args,
    List<Object?> captured,
  ) async {
    for (var i = 0; i < _before.length; i++) {
      // A hook added since the check was asked for reads now.
      final hook = _before[i];
      final value = i < captured.length ? captured[i] : hook.capture?.call();
      final result = await hook.run(user, ability, args, value);
      if (result != null) {
        return result;
      }
    }
    final policy = policyFor(args.isEmpty ? null : args.first);
    if (policy != null && policy.handles(ability)) {
      final before = await policy.before(user, ability);
      if (before != null) {
        return before;
      }
      final policyArgs = args.first is Type ? args.sublist(1) : args;
      return policy.dispatch(user, ability, policyArgs);
    }
    return _abilities[ability]?.call(user, args);
  }

  Future<Authenticatable?> _resolveUser() async {
    if (_isBound) {
      return _boundUser;
    }
    final resolver = _userResolver;
    return resolver == null ? null : await resolver();
  }
}

/// Middleware `can:ability,param1,param2` — route parameters are passed as
/// their bound models (see `Router.bind`) or raw strings.
final class AuthorizeMiddleware implements RunsAfterBindings {
  /// The `can` middleware: 403 (or the status that the policy gave) unless
  /// [ability] is allowed, with route parameters [params] as arguments.
  const AuthorizeMiddleware(this.ability, [this.params = const <String>[]]);

  /// Parses `can:update,post` into the ability and its parameters.
  factory AuthorizeMiddleware.fromParams(List<String> params) {
    if (params.isEmpty) {
      throw ArgumentError(
        'can: middleware requires an ability, e.g. can:update,post',
      );
    }
    return AuthorizeMiddleware(params.first, params.sublist(1));
  }

  /// The ability checked.
  final String ability;

  /// The route parameters passed to the check.
  final List<String> params;

  @override
  List<String> get boundParameters => params;

  @override
  Future<Response> handle(Request request, Next next) async {
    final gate = Container.current.make<AuthorizationGate>();
    final args = <Object?>[
      for (final param in params) _argument(request, param),
    ];
    await gate.authorize(ability, args);
    return next(request);
  }

  static Object? _argument(Request request, String param) {
    try {
      return request.binding<Object?>(param);
    } on StateError {
      return request.routeParams[param] ?? param;
    }
  }
}
