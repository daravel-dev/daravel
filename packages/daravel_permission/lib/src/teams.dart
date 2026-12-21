import 'registrar.dart';

/// Sets the current team (Laravel's `setPermissionsTeamId`), with
/// `PERMISSION_TEAMS` on: a team's key or the team model; null for none.
/// It belongs to the current request, job or command
/// ([PermissionRegistrar.setPermissionsTeamId]).
void setPermissionsTeamId(Object? id) =>
    PermissionRegistrar.current.setPermissionsTeamId(id);

/// The current team (Laravel's `getPermissionsTeamId`); null when none is
/// set.
Object? getPermissionsTeamId() =>
    PermissionRegistrar.current.getPermissionsTeamId();
