import 'package:daravel/daravel.dart';
import 'package:meta/meta.dart';

import 'exceptions.dart';
import 'registrar.dart';
import 'sync.dart';

/// A role (`roles`, spatie/laravel-permission's table).
final class Role extends Model {
  /// The `roles` table, shared with Spatie's permission package.
  static final ModelDefinition<Role> definition = ModelDefinition<Role>(
    table: 'roles',
    factory: Role.new,
    fillable: ['name', 'guard_name'],
    morphClass: r'Spatie\Permission\Models\Role',
  );

  @override
  ModelDefinition<Role> get modelDefinition => Role.definition;

  /// The row id.
  int get id => (getAttr<num>('id')).toInt();

  /// The role's name.
  String get name => getAttr('name');

  /// The guard it belongs to.
  String get guardName => getAttr('guard_name');

  /// The team it belongs to, with `PERMISSION_TEAMS` on; null for a global
  /// role, which can be given in every team.
  Object? get teamId {
    final registrar = PermissionRegistrar.current;
    return registrar.teams ? getAttr<Object?>(registrar.teamsKey) : null;
  }

  /// A query on roles.
  static ModelQuery<Role> query() => definition.query();

  /// Runs between [create]'s check that the name is free and its insert,
  /// in tests: another request creating the role there must not leave two.
  @visibleForTesting
  static Future<void> Function()? debugBeforeInsert;

  /// Creates a role; throws [RoleAlreadyExists] when [guard] has one by
  /// that name.
  ///
  /// With `PERMISSION_TEAMS` on, the role belongs to [team], or to the
  /// current team ([PermissionRegistrar.getPermissionsTeamId]) when none is
  /// given, and the name must not be taken by a role of that team nor by a
  /// global one, as in Spatie. With [global] (or without a current team)
  /// it belongs to no team, and the name must not be taken by another
  /// global role: a team may keep a role of its own by that name, which
  /// wins over the global one in that team ([findByName]).
  static Future<Role> create(
    String name, {
    String? guard,
    Object? team,
    bool global = false,
  }) async {
    if (global && team != null) {
      throw ArgumentError('A global role belongs to no team; got team $team.');
    }
    final registrar = PermissionRegistrar.current;
    final guardName = guard ?? registrar.config.guard;
    final owner = global
        ? null
        : PermissionRegistrar.teamKey(team) ?? registrar.getPermissionsTeamId();
    if (await _find(name, guardName, owner: _Owner(owner)) != null) {
      throw RoleAlreadyExists(name, guardName);
    }
    await debugBeforeInsert?.call();
    final role = query().make({'name': name, 'guard_name': guardName});
    if (registrar.teams) {
      // The team column is named by the configuration, not fillable.
      role.forceFill({registrar.teamsKey: owner});
    }
    try {
      // In a savepoint inside a transaction: PostgreSQL ends a transaction
      // at an error, and findOrCreate reads again after this one.
      await DB.transaction(role.save);
    } on UniqueConstraintViolationException {
      // Made by another request since the check above, which the unique
      // indexes of the names stop (a partial or generated one for global roles, made by the migrations).
      // Any other index can refuse the row too (the primary key, with a
      // PostgreSQL sequence left behind by an import): not a taken name.
      final blind = await _seesOnlySnapshot();
      final made = await _find(
        name,
        guardName,
        owner: _Owner(owner),
        locked: !blind,
      );
      if (made == null && !blind) {
        rethrow;
      }
      throw RoleAlreadyExists(name, guardName);
    }
    return role;
  }

  /// The role [name] of [guard] seen from [owner] (the current team when
  /// null): with `PERMISSION_TEAMS` on, the team's own role first, then a
  /// global one, so that a lookup never depends on the order the database
  /// returns rows in. A null team sees the global roles only.
  ///
  /// With [locked], also a role committed since the transaction began: on
  /// MySQL and MariaDB a plain read keeps to the transaction's first one
  /// (`REPEATABLE READ`), and a locking read does not. The lock is a shared
  /// one, which an insert refused for the name holds already.
  static Future<Role?> _find(
    String name,
    String guard, {
    _Owner? owner,
    bool locked = false,
  }) async {
    // Not on PostgreSQL: it reads what is committed anyway, and a lock
    // there wants a right to update the table.
    final lock =
        locked && (await DB.manager.executor()).dialect != SqlDialect.postgres;
    ModelQuery<Role> named() {
      final named = query().where('name', name).where('guard_name', guard);
      return lock ? named.sharedLock() : named;
    }

    final registrar = _registrar();
    if (registrar == null || !registrar.teams) {
      return named().first();
    }
    final key = registrar.teamsKey;
    final team = owner != null ? owner.team : registrar.getPermissionsTeamId();
    if (team != null) {
      final own = await named().where(key, team).orderBy('id').first();
      if (own != null) {
        return own;
      }
    }
    return named().whereNull(key).orderBy('id').first();
  }

  /// Whether no read of the current transaction may look past its snapshot:
  /// with `innodb_snapshot_isolation` (on by default since MariaDB 11.6) a
  /// locking read of a newer row fails with error 1020 and the server rolls
  /// the whole transaction back, the application's writes included.
  static Future<bool> _seesOnlySnapshot() async {
    if (!DB.manager.inTransaction) {
      return false;
    }
    switch ((await DB.manager.executor()).dialect) {
      case SqlDialect.mysql || SqlDialect.mariadb:
        final rows = await DB.select(
          "SHOW VARIABLES LIKE 'innodb_snapshot_isolation'",
        );
        return rows.any((row) => row.values.contains('ON'));
      default:
        return false;
    }
  }

  /// The registrar, when there is one: a lookup with a guard needs none
  /// (no `withPermissions()`), and without one teams are off.
  static PermissionRegistrar? _registrar() =>
      Container.currentOrNull?.tryMake<PermissionRegistrar>();

  /// With `PERMISSION_TEAMS` on, only the roles of the current team and
  /// the global ones, as Spatie's `findByParam`; only the global ones
  /// without a current team.
  static ModelQuery<Role> _visible(ModelQuery<Role> query, {Object? team}) {
    final registrar = _registrar();
    if (registrar == null || !registrar.teams) {
      return query;
    }
    final key = registrar.teamsKey;
    final seen =
        PermissionRegistrar.teamKey(team) ?? registrar.getPermissionsTeamId();
    return seen == null
        ? query.whereNull(key)
        : query.whereNested((q) => q.whereNull(key).orWhere(key, seen));
  }

  /// The role [name] of [guard] (the configured guard when null); throws
  /// [RoleDoesNotExist] when there is none.
  ///
  /// With `PERMISSION_TEAMS` on, the current team's own role, or else a
  /// global one of that name. Spatie takes whichever of the two the
  /// database returns first; Daravel always takes the team's. [team]
  /// looks from that team instead of the current one.
  static Future<Role> findByName(
    String name, {
    String? guard,
    Object? team,
  }) async {
    final guardName = guard ?? PermissionRegistrar.current.config.guard;
    return await _find(
          name,
          guardName,
          owner: team == null
              ? null
              : _Owner(PermissionRegistrar.teamKey(team)),
        ) ??
        _missing(guardName, RoleDoesNotExist.named(name, guardName));
  }

  /// The role with [id]; throws [RoleDoesNotExist] without one. With
  /// `PERMISSION_TEAMS` on, only a global role or one of the current team,
  /// or of [team] when given.
  static Future<Role> findById(int id, {String? guard, Object? team}) async {
    final guardName = guard ?? PermissionRegistrar.current.config.guard;
    return await _visible(
          query().where('id', id).where('guard_name', guardName),
          team: team,
        ).first() ??
        _missing(guardName, RoleDoesNotExist.withId(id, guardName));
  }

  /// The role [name], created when missing: with `PERMISSION_TEAMS` on,
  /// looked up from, and made in, the team current when it is called.
  static Future<Role> findOrCreate(String name, {String? guard}) async {
    final registrar = PermissionRegistrar.current;
    final guardName = guard ?? registrar.config.guard;
    final team = registrar.teams ? registrar.getPermissionsTeamId() : null;
    final found = await _find(name, guardName, owner: _Owner(team));
    if (found != null) {
      return found;
    }
    try {
      return await create(
        name,
        guard: guardName,
        team: team,
        global: registrar.teams && team == null,
      );
    } on RoleAlreadyExists {
      // Another request made it since the read above: that one.
      final made = await _find(
        name,
        guardName,
        owner: _Owner(team),
        locked: !await _seesOnlySnapshot(),
      );
      if (made != null) {
        return made;
      }
      rethrow;
    }
  }

  /// The permission names this role grants.
  Future<List<String>> permissionNames() async => [
    for (final row
        in await DB
            .table('role_has_permissions')
            .join(
              'permissions',
              'permissions.id',
              '=',
              'role_has_permissions.permission_id',
            )
            .where('role_has_permissions.role_id', id)
            .orderBy('permissions.name')
            .select(['permissions.name'])
            .get())
      '${row['name']}',
  ];

  /// Grants [permissions] (names, ids, [Permission]s, or a list of them) of
  /// this role's guard; they must exist ([PermissionDoesNotExist]).
  Future<void> givePermissionTo(Object permissions) async {
    final resolved = await Permission.resolve(permissions, guardName);
    await CancellationToken.unbroken(() => _give(resolved));
  }

  Future<void> _give(List<Permission> permissions) async {
    for (final permission in permissions) {
      await DB.table('role_has_permissions').insertOrIgnore({
        'permission_id': permission.id,
        'role_id': id,
      });
    }
    await PermissionRegistrar.current.forgetCachedPermissions();
  }

  /// Takes [permissions] from the role.
  Future<void> revokePermissionTo(Object permissions) async {
    final ids = [
      for (final p in await Permission.resolve(permissions, guardName)) p.id,
    ];
    await CancellationToken.unbroken(() async {
      if (ids.isNotEmpty) {
        await DB
            .table('role_has_permissions')
            .where('role_id', id)
            .whereIn('permission_id', ids)
            .delete();
      }
      await PermissionRegistrar.current.forgetCachedPermissions();
    });
  }

  /// Replaces this role's permissions with [permissions].
  Future<void> syncPermissions(Object permissions) async {
    final resolved = await Permission.resolve(permissions, guardName);
    await replaceHeld(
      this,
      held: () => DB.table('role_has_permissions').where('role_id', id),
      give: () => _give(resolved),
    );
  }

  /// Whether the role has [permission]; false for a name that no permission
  /// has, where Spatie throws.
  Future<bool> hasPermissionTo(String permission) async {
    final names = await permissionNames();
    return PermissionRegistrar.current.config.wildcard
        ? PermissionRegistrar.implies(names, permission)
        : names.contains(permission);
  }

  /// Without `global_role` for a role that has a team column, whether
  /// `PERMISSION_TEAMS` is on or not: MySQL before 8.0.13 keeps the index of
  /// the global role names on a generated column of that name, shows it among
  /// the attributes, and refuses it in an insert. On a table without teams a
  /// column of that name is the application's.
  @override
  Model replicate({List<String> except = const []}) => super.replicate(
    except: [
      if (attributes.containsKey(_registrar()?.teamsKey ?? 'team_id'))
        'global_role',
      ...except,
    ],
  );

  @override
  Future<bool> save() => _saveAndForget(super.save);

  @override
  Future<bool> delete() => CancellationToken.unbroken(() async {
    // The row delete() removes, whatever key the model holds now.
    final key = keyForSaveQuery;
    if (!await super.delete()) {
      return false;
    }
    // Without foreign keys (SQLite off), clear the pivots as cascades would.
    await DB.table('role_has_permissions').where('role_id', key).delete();
    await DB.table('model_has_roles').where('role_id', key).delete();
    await PermissionRegistrar.current.forgetCachedPermissions();
    return true;
  });
}

/// A permission (`permissions`, spatie/laravel-permission's table).
final class Permission extends Model {
  /// The `permissions` table, shared with Spatie's permission package.
  static final ModelDefinition<Permission> definition =
      ModelDefinition<Permission>(
        table: 'permissions',
        factory: Permission.new,
        fillable: ['name', 'guard_name'],
        morphClass: r'Spatie\Permission\Models\Permission',
      );

  @override
  ModelDefinition<Permission> get modelDefinition => Permission.definition;

  /// The row id.
  int get id => (getAttr<num>('id')).toInt();

  /// The permission's name.
  String get name => getAttr('name');

  /// The guard it belongs to.
  String get guardName => getAttr('guard_name');

  /// A query on permissions.
  static ModelQuery<Permission> query() => definition.query();

  /// Sets the current team, with `PERMISSION_TEAMS` on
  /// ([PermissionRegistrar.setPermissionsTeamId], Laravel's
  /// `setPermissionsTeamId`).
  static void setTeamId(Object? id) =>
      PermissionRegistrar.current.setPermissionsTeamId(id);

  /// The current team ([PermissionRegistrar.getPermissionsTeamId]).
  static Object? get teamId =>
      PermissionRegistrar.current.getPermissionsTeamId();

  /// Creates a permission; throws [PermissionAlreadyExists] when [guard] has
  /// one by that name, also one that another request made meanwhile.
  static Future<Permission> create(String name, {String? guard}) async {
    final guardName = guard ?? PermissionRegistrar.current.config.guard;
    if (await _find(name, guardName) != null) {
      throw PermissionAlreadyExists(name, guardName);
    }
    final permission = query().make({'name': name, 'guard_name': guardName});
    try {
      // As in [Role.create]: in a savepoint inside a transaction, and read
      // again after a refusal, which another index may have made.
      await DB.transaction(permission.save);
    } on UniqueConstraintViolationException {
      final blind = await Role._seesOnlySnapshot();
      if (!blind && await _find(name, guardName, locked: true) == null) {
        rethrow;
      }
      throw PermissionAlreadyExists(name, guardName);
    }
    return permission;
  }

  /// The permission [name] of [guard]; with [locked], also one committed
  /// since the transaction began, as in [Role._find].
  static Future<Permission?> _find(
    String name,
    String guard, {
    bool locked = false,
  }) async {
    final named = query().where('name', name).where('guard_name', guard);
    final lock =
        locked && (await DB.manager.executor()).dialect != SqlDialect.postgres;
    return (lock ? named.sharedLock() : named).first();
  }

  /// The permission [name]; throws [PermissionDoesNotExist] without one.
  static Future<Permission> findByName(String name, {String? guard}) async {
    final guardName = guard ?? PermissionRegistrar.current.config.guard;
    return await _find(name, guardName) ??
        _missing(guardName, PermissionDoesNotExist.named(name, guardName));
  }

  /// The permission with [id]; throws [PermissionDoesNotExist] without one.
  static Future<Permission> findById(int id, {String? guard}) async {
    final guardName = guard ?? PermissionRegistrar.current.config.guard;
    return await query()
            .where('id', id)
            .where('guard_name', guardName)
            .first() ??
        _missing(guardName, PermissionDoesNotExist.withId(id, guardName));
  }

  /// The permission [name], created when missing; the one that another
  /// request made meanwhile, when there is one.
  static Future<Permission> findOrCreate(String name, {String? guard}) async {
    final guardName = guard ?? PermissionRegistrar.current.config.guard;
    final found = await _find(name, guardName);
    if (found != null) {
      return found;
    }
    try {
      return await create(name, guard: guardName);
    } on PermissionAlreadyExists {
      final locked = !await Role._seesOnlySnapshot();
      final made = await _find(name, guardName, locked: locked);
      if (made == null) {
        rethrow;
      }
      return made;
    }
  }

  /// [permissions] (a name, an id, a [Permission], or a list of them) as stored
  /// permissions of [guard]; a [Permission] of another guard throws
  /// [GuardDoesNotMatch].
  static Future<List<Permission>> resolve(
    Object permissions,
    String guard,
  ) async => [
    for (final item in permissions is Iterable ? permissions : [permissions])
      switch (item) {
        final Permission permission when permission.guardName == guard =>
          permission,
        final Permission permission => throw GuardDoesNotMatch(
          permission.guardName,
          guard,
        ),
        final int id => await findById(id, guard: guard),
        _ => await findByName('$item', guard: guard),
      },
  ];

  @override
  Future<bool> save() => _saveAndForget(super.save);

  @override
  Future<bool> delete() => CancellationToken.unbroken(() async {
    // The row delete() removes, whatever key the model holds now.
    final key = keyForSaveQuery;
    if (!await super.delete()) {
      return false;
    }
    await DB.table('role_has_permissions').where('permission_id', key).delete();
    await DB
        .table('model_has_permissions')
        .where('permission_id', key)
        .delete();
    await PermissionRegistrar.current.forgetCachedPermissions();
    return true;
  });
}

/// Throws [error], a role or permission of [guard] that does not exist,
/// after starting [PermissionRegistrar.checkGuard] in the background when
/// [guard] is the configured one: its warning says why every lookup of it
/// fails. Without a registrar (no `withPermissions()`), it only throws.
Never _missing(String guard, Object error) {
  final PermissionRegistrar registrar;
  try {
    registrar = PermissionRegistrar.current;
  } on Object {
    throw error;
  }
  registrar.startGuardCheck(guard);
  throw error;
}

/// Saves by [save] and forgets the cached roles and permissions, as
/// Spatie's `RefreshesPermissionCache` does on `saved`: checks go by the
/// names and guards a role or a permission has now.
Future<bool> _saveAndForget(Future<bool> Function() save) =>
    CancellationToken.unbroken(() async {
      if (!await save()) {
        return false;
      }
      await Role._registrar()?.forgetCachedPermissions();
      return true;
    });

/// The team a role lookup is made for, null for the global roles only, as
/// opposed to no owner given: the current team.
final class _Owner {
  const _Owner(this.team);

  final Object? team;
}
