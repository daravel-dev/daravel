import 'package:daravel/daravel.dart';

import 'migration.dart';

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
    this.teams = false,
    this.teamForeignKey = 'team_id',
  });

  /// The settings in `PERMISSION_*`; an empty `PERMISSION_GUARD` is
  /// `web`, as an unset one is.
  factory PermissionConfig.fromEnv(Env env) {
    final superAdmin = env.maybeString('PERMISSION_SUPER_ADMIN_ROLE');
    final guard = env.maybeString('PERMISSION_GUARD');
    final teamKey = env.maybeString('PERMISSION_TEAM_FOREIGN_KEY')?.trim();
    return PermissionConfig(
      guard: guard == null || guard.isEmpty ? 'web' : guard,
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
      teams: env.boolean('PERMISSION_TEAMS', false),
      teamForeignKey: teamKey == null || teamKey.isEmpty ? 'team_id' : teamKey,
    );
  }

  /// The `guard_name` of roles and permissions a model gets when it does not
  /// say ([HasRoles.guardName]): `web`, Laravel's default guard, so rows
  /// written by a Laravel application match (`PERMISSION_GUARD`).
  /// spatie/laravel-permission falls back to `auth.defaults.guard`
  /// instead; Daravel keeps `web` in 1.x, so an application sharing the
  /// tables with one whose guard is another sets `PERMISSION_GUARD` to it
  /// ([PermissionRegistrar.checkGuard] warns when no row is of this one).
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

  /// Whether roles and their assignments belong to teams
  /// (`PERMISSION_TEAMS`, Spatie's `permission.teams`), off by default: a
  /// role holds only in the team it was given in, the current one
  /// (`setPermissionsTeamId`). The tables need the team column
  /// ([CreatePermissionTables] adds it while this is on,
  /// [AddPermissionTeamFields] to tables made without it).
  final bool teams;

  /// The team column of `roles`, `model_has_roles` and
  /// `model_has_permissions` (`PERMISSION_TEAM_FOREIGN_KEY`, Spatie's
  /// `permission.column_names.team_foreign_key`): `team_id`.
  final String teamForeignKey;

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
    'teams': teams,
    'column_names': {'team_foreign_key': teamForeignKey},
  };
}
