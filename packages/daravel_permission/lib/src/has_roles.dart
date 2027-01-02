import 'package:daravel/daravel.dart';

import 'exceptions.dart';
import 'model_ids.dart';
import 'models.dart';
import 'morph_types.dart';
import 'registrar.dart';
import 'sync.dart';

/// Roles and permissions for a model (spatie/laravel-permission's
/// `HasRoles`), stored in `model_has_roles` and `model_has_permissions`
/// under the model's alias in [Relation.morphMap], else its morph class
/// (`App\Models\User`), as Laravel stores them. Rows under the class of a
/// model that has an alias now still count:
///
/// ```dart
/// final class User extends Model with AuthenticatableModel, HasRoles { ... }
///
/// await user.assignRole('writer');
/// await user.givePermissionTo('posts.publish');
/// if (await user.hasPermissionTo('posts.edit')) { ... }
/// ```
///
/// Checks read the [PermissionRegistrar]'s cache; changes made through these
/// methods clear it on every isolate.
base mixin HasRoles on Model {
  /// The guard this model's roles and permissions belong to (Spatie's
  /// `$guard_name`); `PERMISSION_GUARD` unless overridden.
  String get guardName => PermissionRegistrar.current.config.guard;

  /// What the rows of this model hold as `model_type`: its alias in
  /// [Relation.morphMap] and its class.
  List<String> get _types {
    final definition = modelDefinition;
    for (final MapEntry(:key, :value) in Relation.morphMap().entries) {
      if (identical(value(), definition)) {
        return morphTypesOf(key);
      }
    }
    return morphTypesOf(definition.morphClass);
  }

  /// What a new row holds, as in Laravel: a model that an enforced morph map
  /// lacks is a [StateError].
  String get _newType => Relation.morphClassOf(modelDefinition);

  Object get _id =>
      key ??
      (throw StateError('Save the $runtimeType before giving it roles.'));

  /// Refuses a model that has been deleted: its rows would be those of the
  /// next model with its key, where one is given again (a key that the
  /// application sets, a table made without `AUTOINCREMENT`). Spatie writes
  /// none for it either (`$model->exists`). One that the application made
  /// itself for a row that is there was never read, and is taken by its word.
  void _requireRow() {
    if (!exists && original[modelDefinition.primaryKey] != null) {
      throw ModelNotFoundException(Relation.morphClassOf(modelDefinition), [
        _id,
      ]);
    }
  }

  Future<Access> _access(String? guard, Object? team) => PermissionRegistrar
      .current
      .accessOf(_types.first, _id, guard ?? guardName, team: team);

  /// The team a check looks in: [team] when given, else the current one,
  /// read once when the check is called, so that a team set while it runs
  /// changes none of it ([PermissionRegistrar.currentTeam]). A given team
  /// is resolved to its key then too ([PermissionRegistrar.teamKey]): a
  /// team [Model] whose key changes while the check runs changes none of
  /// it either, and a check of several looks in one team.
  static Object? _checkTeam(Object? team) {
    final registrar = PermissionRegistrar.current;
    if (!registrar.teams) {
      return null;
    }
    return identical(team, PermissionRegistrar.currentTeam)
        ? registrar.getPermissionsTeamId()
        : PermissionRegistrar.teamKey(team);
  }

  /// The team of a change made now: with `PERMISSION_TEAMS` on, the
  /// current team, which must be set ([PermissionRegistrar.assignmentTeam]),
  /// read once, before the call's first await, so that a team set while it
  /// runs changes none of it; null with teams off.
  static Object? _changeTeam() {
    final registrar = PermissionRegistrar.current;
    return registrar.teams ? registrar.assignmentTeam() : null;
  }

  /// The team column and value of a pivot row written in [team].
  static Map<String, Object?> _teamColumn(Object? team) {
    final registrar = PermissionRegistrar.current;
    return registrar.teams ? {registrar.teamsKey: team} : const {};
  }

  /// [query] on a pivot, kept to [team]'s rows with `PERMISSION_TEAMS` on
  /// (Spatie's `wherePivot`).
  static QueryBuilder _inTeam(QueryBuilder query, String table, Object? team) {
    final registrar = PermissionRegistrar.current;
    return registrar.teams
        ? query.where('$table.${registrar.teamsKey}', team)
        : query;
  }

  /// The ids of the rows of [table] (`roles`, `permissions`) of this guard.
  QueryBuilder _ofGuard(String table) =>
      DB.table(table).where('guard_name', guardName).select(['id']);

  // ---------------------------------------------------------------------
  // Roles.

  /// [roles] as seen from [team] (a role of that team, or a global one).
  Future<List<Role>> _roles(Object roles, Object? team) async => [
    for (final item in roles is Iterable ? roles : [roles])
      switch (item) {
        final Role role when role.guardName == guardName => role,
        final Role role => throw GuardDoesNotMatch(role.guardName, guardName),
        final int id => await Role.findById(id, guard: guardName, team: team),
        _ => await Role.findByName('$item', guard: guardName, team: team),
      },
  ];

  /// [_roles] to give in [team]: a [Role] of another team is refused as its
  /// id is. Taking such a role away stays possible.
  Future<List<Role>> _rolesToGive(Object roles, Object? team) async {
    final found = await _roles(roles, team);
    for (final role in found) {
      if (role.teamId case final own? when '$own' != '$team') {
        throw RoleDoesNotExist.withId(role.id, guardName);
      }
    }
    return found;
  }

  /// Gives this model [roles]: a name, a [Role], an id, or a list of them.
  ///
  /// With `PERMISSION_TEAMS` on, they are given in the current team, which
  /// must be set ([PermissionRegistrar.setPermissionsTeamId]); a role of
  /// another team is not found.
  Future<void> assignRole(Object roles) async {
    final team = _changeTeam();
    await _assign(await _rolesToGive(roles, team), team, _newType);
  }

  Future<void> _assign(List<Role> roles, Object? team, String type) async {
    if (roles.isNotEmpty) {
      _requireRow();
      await ensureHoldsModelId('model_has_roles', _id);
    }
    await CancellationToken.unbroken(() async {
      await insertPivots('model_has_roles', [
        for (final role in roles)
          {
            'role_id': role.id,
            'model_type': type,
            'model_id': _id,
            ..._teamColumn(team),
          },
      ]);
      await PermissionRegistrar.current.forgetCachedPermissions();
    });
  }

  /// Removes [roles] (names, ids or models) from the user; with
  /// `PERMISSION_TEAMS` on, in the current team, which must be set.
  Future<void> removeRole(Object roles) async {
    final team = _changeTeam();
    final ids = [for (final role in await _roles(roles, team)) role.id];
    final holds = await canHoldModelId('model_has_roles', _id);
    await CancellationToken.unbroken(() async {
      if (ids.isNotEmpty && holds) {
        await _inTeam(
          DB
              .table('model_has_roles')
              .whereIn('model_type', _types)
              .where('model_id', _id)
              .whereIn('role_id', ids),
          'model_has_roles',
          team,
        ).delete();
      }
      await PermissionRegistrar.current.forgetCachedPermissions();
    });
  }

  /// Replaces this model's roles (of its guard) with [roles]; with
  /// `PERMISSION_TEAMS` on, in the current team, which must be set; a role
  /// of another team is not found.
  Future<void> syncRoles(Object roles) async {
    final team = _changeTeam();
    final resolved = await _rolesToGive(roles, team);
    final type = _newType;
    if (!await canHoldModelId('model_has_roles', _id)) {
      return _assign(resolved, team, type); // Refuses, unless there is none.
    }
    await replaceHeld(
      this,
      // Of this guard only.
      held: () => _inTeam(
        DB
            .table('model_has_roles')
            .whereIn('model_type', _types)
            .where('model_id', _id)
            .whereIn('role_id', _ofGuard('roles')),
        'model_has_roles',
        team,
      ),
      give: () => _assign(resolved, team, type),
    );
  }

  /// What a check looks for in [roles]: a [Role] or an id by its id, a name
  /// (`'admin|writer'` split, as Spatie reads a pipe-separated string) by
  /// its name among the roles held, which with `PERMISSION_TEAMS` on are
  /// the current team's and the global ones. A [Role] of another guard
  /// matches nothing, its id being none of this guard's (Spatie matches a
  /// Role object by key, so the `admin` role of the `admin` guard is not
  /// the `admin` role of `web`).
  static List<_Wanted> _wanted(Object roles) => [
    for (final item in roles is Iterable ? roles : [roles])
      if (item is Role)
        _Wanted.id(item.id)
      else if (item is int)
        _Wanted.id(item)
      else
        for (final name in '$item'.split('|')) _Wanted.name(name.trim()),
  ];

  Future<List<HeldRole>> _held(String? guard, Object? team) =>
      PermissionRegistrar.current.heldRoles(
        _types.first,
        _id,
        guard ?? guardName,
        team: _checkTeam(team),
      );

  /// Whether this model has any of [roles] (a name, `'a|b'`, a [Role], an
  /// id, or a list). With `PERMISSION_TEAMS` on, in [team], the current
  /// team unless given (null for none); so for every check below.
  Future<bool> hasRole(
    Object roles, {
    String? guard,
    Object? team = PermissionRegistrar.currentTeam,
  }) async {
    final held = await _held(guard, team);
    return _wanted(roles).any((w) => held.any(w.matches));
  }

  /// Whether the user has any of [roles].
  Future<bool> hasAnyRole(
    Object roles, {
    String? guard,
    Object? team = PermissionRegistrar.currentTeam,
  }) => hasRole(roles, guard: guard, team: team);

  /// Whether the user has every one of [roles].
  Future<bool> hasAllRoles(
    Object roles, {
    String? guard,
    Object? team = PermissionRegistrar.currentTeam,
  }) async {
    final held = await _held(guard, team);
    return _wanted(roles).every((w) => held.any(w.matches));
  }

  /// Whether this model's roles are exactly [roles].
  Future<bool> hasExactRoles(
    Object roles, {
    String? guard,
    Object? team = PermissionRegistrar.currentTeam,
  }) async {
    final held = await _held(guard, team);
    final wanted = _wanted(roles);
    return wanted.every((w) => held.any(w.matches)) &&
        held.every((role) => wanted.any((w) => w.matches(role)));
  }

  /// The names of the user's roles.
  Future<List<String>> getRoleNames({String? guard}) async => (await _access(
    guard,
    _checkTeam(PermissionRegistrar.currentTeam),
  )).roles.toList()..sort();

  // ---------------------------------------------------------------------
  // Direct permissions.

  /// Gives [permissions] (names, ids, [Permission]s, or a list of them) to
  /// the user directly.
  /// With `PERMISSION_TEAMS` on, in the current team, which must be set.
  Future<void> givePermissionTo(Object permissions) async {
    final team = _changeTeam();
    await _give(
      await Permission.resolve(permissions, guardName),
      team,
      _newType,
    );
  }

  Future<void> _give(
    List<Permission> permissions,
    Object? team,
    String type,
  ) async {
    if (permissions.isNotEmpty) {
      _requireRow();
      await ensureHoldsModelId('model_has_permissions', _id);
    }
    await CancellationToken.unbroken(() async {
      await insertPivots('model_has_permissions', [
        for (final permission in permissions)
          {
            'permission_id': permission.id,
            'model_type': type,
            'model_id': _id,
            ..._teamColumn(team),
          },
      ]);
      await PermissionRegistrar.current.forgetCachedPermissions();
    });
  }

  /// Takes [permissions] the user was given directly; with
  /// `PERMISSION_TEAMS` on, in the current team, which must be set.
  Future<void> revokePermissionTo(Object permissions) async {
    final team = _changeTeam();
    final ids = [
      for (final p in await Permission.resolve(permissions, guardName)) p.id,
    ];
    final holds = await canHoldModelId('model_has_permissions', _id);
    await CancellationToken.unbroken(() async {
      if (ids.isNotEmpty && holds) {
        await _inTeam(
          DB
              .table('model_has_permissions')
              .whereIn('model_type', _types)
              .where('model_id', _id)
              .whereIn('permission_id', ids),
          'model_has_permissions',
          team,
        ).delete();
      }
      await PermissionRegistrar.current.forgetCachedPermissions();
    });
  }

  /// Makes [permissions] the user's only direct permissions; with
  /// `PERMISSION_TEAMS` on, in the current team, which must be set.
  Future<void> syncPermissions(Object permissions) async {
    final team = _changeTeam();
    final resolved = await Permission.resolve(permissions, guardName);
    final type = _newType;
    if (!await canHoldModelId('model_has_permissions', _id)) {
      return _give(resolved, team, type); // Refuses, unless there is none.
    }
    await replaceHeld(
      this,
      // Of this guard only: a direct permission of another guard stays.
      held: () => _inTeam(
        DB
            .table('model_has_permissions')
            .whereIn('model_type', _types)
            .where('model_id', _id)
            .whereIn('permission_id', _ofGuard('permissions')),
        'model_has_permissions',
        team,
      ),
      give: () => _give(resolved, team, type),
    );
  }

  /// Whether this model has [permission], directly or through a role (with
  /// `PERMISSION_WILDCARD`, also through `posts.*`). Throws
  /// [PermissionDoesNotExist] for a permission no one could have, as Spatie
  /// does; [checkPermissionTo] answers `false` instead.
  Future<bool> hasPermissionTo(
    String permission, {
    String? guard,
    Object? team = PermissionRegistrar.currentTeam,
  }) async {
    final registrar = PermissionRegistrar.current;
    final guardName = guard ?? this.guardName;
    final granted = (await _access(guardName, _checkTeam(team))).permissions;
    if (registrar.config.wildcard) {
      return PermissionRegistrar.implies(granted, permission);
    }
    if (granted.contains(permission)) {
      return true;
    }
    if (!(await registrar.permissionNames(guardName)).contains(permission)) {
      throw PermissionDoesNotExist.named(permission, guardName);
    }
    return false;
  }

  /// Whether the user has [permission]; throws when it does not exist.
  Future<bool> checkPermissionTo(
    String permission, {
    String? guard,
    Object? team = PermissionRegistrar.currentTeam,
  }) async {
    try {
      return await hasPermissionTo(permission, guard: guard, team: team);
    } on PermissionDoesNotExist {
      return false;
    }
  }

  /// Whether the user has any of [permissions], all looked up in one team.
  Future<bool> hasAnyPermission(
    List<String> permissions, {
    Object? team = PermissionRegistrar.currentTeam,
  }) async {
    final checked = _checkTeam(team);
    for (final permission in permissions) {
      if (await checkPermissionTo(permission, team: checked)) {
        return true;
      }
    }
    return false;
  }

  /// Whether the user has every one of [permissions], all looked up in one
  /// team.
  Future<bool> hasAllPermissions(
    List<String> permissions, {
    Object? team = PermissionRegistrar.currentTeam,
  }) async {
    final checked = _checkTeam(team);
    for (final permission in permissions) {
      if (!await checkPermissionTo(permission, team: checked)) {
        return false;
      }
    }
    return true;
  }

  /// Whether [permission] was given to this model itself, not via a role;
  /// false for a name that no permission has, where Spatie throws.
  Future<bool> hasDirectPermission(String permission) async {
    final given = _inTeam(
      DB
          .table('model_has_permissions')
          .join(
            'permissions',
            'permissions.id',
            '=',
            'model_has_permissions.permission_id',
          )
          .whereIn('model_has_permissions.model_type', _types)
          .where('model_has_permissions.model_id', _id)
          .where('permissions.name', permission)
          .where('permissions.guard_name', guardName),
      'model_has_permissions',
      PermissionRegistrar.current.getPermissionsTeamId(),
    );
    return await canHoldModelId('model_has_permissions', _id) &&
        await given.count() > 0;
  }

  /// Every permission name this model has, directly or through roles.
  Future<List<String>> getAllPermissions({String? guard}) async =>
      (await _access(
        guard,
        _checkTeam(PermissionRegistrar.currentTeam),
      )).permissions.toList()..sort();

  /// The names of the user's permissions, through roles too.
  Future<List<String>> getPermissionNames({String? guard}) =>
      getAllPermissions(guard: guard);

  /// How many [withoutEvents] run, as in [deleteQuietly]: two at once end in
  /// any order.
  int _quiet = 0;

  @override
  Future<R> withoutEvents<R>(Future<R> Function() body) async {
    _quiet++;
    try {
      return await super.withoutEvents(body);
    } finally {
      _quiet--;
    }
  }

  /// Also takes away the roles and the direct permissions of the model, in
  /// every team, as Spatie does, so that a later model with the same key
  /// starts without them. A soft delete keeps them for [restore], and so do
  /// [deleteQuietly] and a delete by a query, as in Laravel.
  @override
  Future<bool> delete() => modelDefinition.softDeletes
      ? super.delete()
      : _deleteWithGrants(super.delete);

  /// [delete], which a soft deleted model needs to lose its roles.
  @override
  Future<bool> forceDelete() => modelDefinition.softDeletes
      ? _deleteWithGrants(super.forceDelete)
      : super.forceDelete();

  Future<bool> _deleteWithGrants(Future<bool> Function() delete) => deleteWhole(
    this,
    () async {
      // The row delete() removes, whatever key the model holds now.
      final id = keyForSaveQuery;
      final quiet = _quiet > 0;
      if (!await delete()) {
        return false;
      }
      final registrar = Container.currentOrNull?.tryMake<PermissionRegistrar>();
      if (quiet || registrar == null || !await _hasTables(registrar)) {
        return true;
      }
      var taken = 0;
      for (final table in ['model_has_roles', 'model_has_permissions']) {
        if (!await canHoldModelId(table, id)) {
          continue;
        }
        taken += await DB
            .table(table)
            .whereIn('model_type', _types)
            .where('model_id', id)
            .delete();
      }
      if (taken > 0) {
        await registrar.forgetCachedPermissions();
      }
      return true;
    },
  );

  /// Whether the tables are there, asked until they are: an error for a
  /// missing one would end the caller's transaction on PostgreSQL.
  static Future<bool> _hasTables(PermissionRegistrar registrar) async {
    if (_withTables[registrar] ?? false) {
      return true;
    }
    final schema = await Schema.builder();
    return _withTables[registrar] =
        await schema.hasTable('model_has_roles') &&
        await schema.hasTable('model_has_permissions');
  }

  static final Expando<bool> _withTables = Expando<bool>();
}

/// What a role check looks for ([HasRoles.hasRole]): a role by its id or
/// by its name.
final class _Wanted {
  const _Wanted.id(int this.id) : name = null;
  const _Wanted.name(String this.name) : id = null;

  final int? id;
  final String? name;

  bool matches(HeldRole role) => id != null ? role.id == id : role.name == name;
}
