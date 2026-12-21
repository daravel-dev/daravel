import 'package:daravel/daravel.dart';

import 'config.dart';
import 'gate_team.dart';
import 'has_roles.dart';
import 'middleware.dart';
import 'registrar.dart';

/// `withPermissions()` on the application builder.
extension PermissionApplicationBuilder on ApplicationBuilder {
  /// Adds database roles and permissions (spatie/laravel-permission):
  ///
  /// - the `role`, `permission` and `role_or_permission` middleware;
  /// - a gate hook, so `Gate.allows('posts.edit')`, `can:posts.edit` and
  ///   policies' callers see the user's permissions ([HasRoles]);
  /// - the [PermissionRegistrar] cache (`PERMISSION_*` settings).
  ApplicationBuilder withPermissions() =>
      withConfig<PermissionConfig>(PermissionConfig.fromEnv)
          .withBindings(
            (container) => container.singleton<PermissionRegistrar>((c) {
              final config = c.make<ConfigRepository>();
              return PermissionRegistrar(
                config.section<PermissionConfig>(),
                // One version for every server (a cluster default store) or
                // every process of the machine (the file store).
                () {
                  final cache = c.make<CacheManager>();
                  final store = cache.store();
                  return store.scope == StateScope.cluster
                      ? store
                      : cache.store('file');
                },
              );
            }),
          )
          .withMiddleware(
            (middleware) => middleware
              ..aliasFactory('role', RoleMiddleware.new)
              ..aliasFactory('permission', PermissionMiddleware.new)
              ..aliasFactory(
                'role_or_permission',
                RoleOrPermissionMiddleware.new,
              ),
          )
          // The team is read when the check is asked for: the gate awaits
          // the user before its hooks run, and a team set meanwhile must
          // not decide it.
          .withPolicies(
            (gate) => gate.beforeWith<CallTeam?>(
              _callTeam,
              (user, ability, args, team) =>
                  _permissionCheck(user, ability, team),
            ),
          )
          .withProviders([const _InvalidationRelay()])
          .withShutdown(
            (container) async =>
                container.resolved<PermissionRegistrar>()?.close(),
          );
}

/// Subscribes the registrar to the coordinator's invalidation channel, so
/// a role or permission revoked on one worker isolate is forgotten on the
/// others at once, not at their next read of the shared version.
final class _InvalidationRelay extends ServiceProvider {
  const _InvalidationRelay();

  @override
  Future<void> boot(Container container) => container
      .make<PermissionRegistrar>()
      .listen(container.make<Broadcaster>());
}

/// Spatie's `Gate::before`: a permission the user has answers `true`; any
/// other ability goes on to the gate's definitions and policies (`null`).
/// `PERMISSION_SUPER_ADMIN_ROLE` passes everything.
///
/// Called directly, it reads the team when called. The gate that
/// [withPermissions] sets up reads it when the check is asked for
/// (`Gate.forUser(user).allows(...)`), before awaiting the user.
Future<Object?> permissionGateHook(
  Authenticatable? user,
  String ability,
  List<Object?> args,
) => _permissionCheck(user, ability, _callTeam());

/// The team now; null when no application is current to say (a gate used
/// outside one), and the check reads it itself. Inside [withGateTeam], the
/// team given there.
CallTeam? _callTeam() {
  if (gateTeam() case final pinned?) {
    return pinned;
  }
  final PermissionRegistrar registrar;
  try {
    registrar = PermissionRegistrar.current;
  } on StateError {
    return null;
  }
  return (team: registrar.teams ? registrar.getPermissionsTeamId() : null);
}

Future<Object?> _permissionCheck(
  Authenticatable? user,
  String ability,
  CallTeam? call,
) async {
  if (user case final HasRoles model) {
    final registrar = PermissionRegistrar.current;
    // Both checks in the team of the call, read once.
    // Read now when it could not be when the check was asked for.
    final team = (call ?? _callTeam()!).team;
    final superAdmin = registrar.config.superAdminRole;
    if (superAdmin != null && await model.hasRole(superAdmin, team: team)) {
      return true;
    }
    return await model.checkPermissionTo(ability, team: team) ? true : null;
  }
  return null;
}
