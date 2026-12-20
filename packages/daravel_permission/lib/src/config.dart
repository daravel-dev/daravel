import 'package:daravel/daravel.dart';

/// `config/permission.php` (spatie/laravel-permission).
final class PermissionConfig implements ConfigSection {
  /// Permission settings; usually from `.env` (`PERMISSION_*`).
  const PermissionConfig({
    this.guard = 'web',
    this.cacheTtl = const Duration(minutes: 5),
    this.wildcard = false,
    this.superAdminRole,
    this.displayRoleInException = false,
    this.displayPermissionInException = false,
    this.guardCheck = true,
  });

  /// The settings in `PERMISSION_*`. The guard is `PERMISSION_GUARD`, else
  /// `AUTH_GUARD`, else `web`; an empty one counts as unset.
  factory PermissionConfig.fromEnv(Env env) {
    final superAdmin = env.maybeString('PERMISSION_SUPER_ADMIN_ROLE');
    String? set(String key) => switch (env.maybeString(key)) {
      final String value when value.isNotEmpty => value,
      _ => null,
    };
    return PermissionConfig(
      guard: set('PERMISSION_GUARD') ?? set('AUTH_GUARD') ?? 'web',
      cacheTtl: env.duration(
        'PERMISSION_CACHE_TTL',
        const Duration(minutes: 5),
      ),
      wildcard: env.boolean('PERMISSION_WILDCARD', false),
      superAdminRole: superAdmin == null || superAdmin.isEmpty
          ? null
          : superAdmin,
      displayRoleInException: env.boolean(
        'PERMISSION_DISPLAY_ROLE_IN_EXCEPTION',
        false,
      ),
      displayPermissionInException: env.boolean(
        'PERMISSION_DISPLAY_PERMISSION_IN_EXCEPTION',
        false,
      ),
      guardCheck: env.boolean(
        'PERMISSION_GUARD_CHECK',
        env.string('APP_ENV', 'production') != 'testing',
      ),
    );
  }

  /// The `guard_name` of roles and permissions a model gets when it does not
  /// say ([HasRoles.guardName]): `PERMISSION_GUARD`, else the auth default
  /// guard when `AUTH_GUARD` sets it, as spatie/laravel-permission takes
  /// `auth.defaults.guard`, else `web`, Laravel's default guard, so rows
  /// written by a Laravel application match. Daravel's own auth default
  /// (`token`, when `AUTH_GUARD` is unset) is not taken: no Laravel table
  /// uses it. [PermissionRegistrar.checkGuard] warns when no row is of
  /// this guard.
  final String guard;

  /// How long a model's roles and permissions are kept in memory
  /// (`PERMISSION_CACHE_TTL`). Changes made through Daravel apply at once on
  /// every isolate; changes made by a Laravel application sharing the
  /// tables, within this time.
  final Duration cacheTtl;

  /// `posts.*` grants `posts.edit` (`PERMISSION_WILDCARD`, Spatie's
  /// `enable_wildcard_permission`).
  final bool wildcard;

  /// A role that passes every gate check (`PERMISSION_SUPER_ADMIN_ROLE`):
  /// Spatie's documented `Gate::before` pattern, off by default.
  final String? superAdminRole;

  /// Spatie's `display_role_in_exception` and
  /// `display_permission_in_exception`.
  final bool displayRoleInException;

  /// Whether the 403 names the missing permission.
  final bool displayPermissionInException;

  /// Whether [PermissionRegistrar.checkGuard] looks at the tables, once,
  /// after the first check of [guard]: it logs a warning when `roles` or
  /// `permissions` has rows and none of them is of [guard]. `true` by
  /// default in this constructor; [PermissionConfig.fromEnv] reads
  /// `PERMISSION_GUARD_CHECK`, which defaults to `false` when `APP_ENV` is
  /// `testing` and to `true` otherwise.
  final bool guardCheck;

  @override
  String get key => 'permission';

  @override
  Map<String, Object?> toMap() => {
    'guard': guard,
    'cache_ttl_seconds': cacheTtl.inSeconds,
    'enable_wildcard_permission': wildcard,
    'super_admin_role': superAdminRole,
    'display_role_in_exception': displayRoleInException,
    'display_permission_in_exception': displayPermissionInException,
    'guard_check': guardCheck,
  };
}
