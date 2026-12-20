import 'package:daravel/daravel.dart';

import 'config.dart';

/// The permission settings of the running application, or the defaults
/// (teams off) without one.
PermissionConfig _config() {
  try {
    return Container.current
        .make<ConfigRepository>()
        .section<PermissionConfig>();
  } on Object {
    return const PermissionConfig();
  }
}

/// spatie/laravel-permission's five tables (v6), with its column, key and
/// index names, so a Laravel application can share them. With
/// `PERMISSION_TEAMS` on, in Spatie's teams shape: a nullable team column
/// on `roles` (null for a global role), unique with the name and the guard,
/// and a team column in the primary keys of `model_has_roles` and
/// `model_has_permissions` ([PermissionConfig.teamForeignKey]).
///
/// It creates nothing when `permissions` exists already: a Laravel
/// application that ran Spatie's own migration (under its own timestamped
/// name) owns the tables. Tables made without teams get them from
/// [AddPermissionTeamFields].
final class CreatePermissionTables extends Migration {
  /// The migration creating the permission tables, as Spatie's.
  const CreatePermissionTables();

  @override
  String get name => '2026_10_27_000000_create_permission_tables';

  @override
  Future<void> up(SchemaBuilder schema) async {
    if (await schema.hasTable('permissions')) {
      return;
    }
    final config = _config();
    final teams = config.teams;
    final team = config.teamForeignKey;
    await schema.create('permissions', (table) {
      table.id();
      table.string('name');
      table.string('guard_name');
      table.timestamps();
      table.unique(['name', 'guard_name']);
    });
    await schema.create('roles', (table) {
      table.id();
      if (teams) {
        table.unsignedBigInteger(team).nullable();
        table.index([team], name: 'roles_team_foreign_key_index');
      }
      table.string('name');
      table.string('guard_name');
      table.timestamps();
      table.unique([if (teams) team, 'name', 'guard_name']);
    });
    await schema.create(
      'model_has_permissions',
      (table) => modelHasPermissions(table, team: teams ? team : null),
    );
    await schema.create(
      'model_has_roles',
      (table) => modelHasRoles(table, team: teams ? team : null),
    );
    await schema.create('role_has_permissions', (table) {
      table.unsignedBigInteger('permission_id');
      table.unsignedBigInteger('role_id');
      table
          .foreign(['permission_id'])
          .references('id')
          .on('permissions')
          .cascadeOnDelete();
      table.foreign(['role_id']).references('id').on('roles').cascadeOnDelete();
      table.primary([
        'permission_id',
        'role_id',
      ], name: 'role_has_permissions_permission_id_role_id_primary');
    });
  }

  /// `model_has_permissions` as Spatie makes it, in the teams shape with
  /// [team], the team column.
  static void modelHasPermissions(
    Blueprint table, {
    String? team,
    Object? teamDefault,
  }) => _modelHas(
    table,
    pivot: 'permission_id',
    parent: 'permissions',
    primary: 'model_has_permissions_permission_model_type_primary',
    team: team,
    teamDefault: teamDefault,
  );

  /// `model_has_roles` as Spatie makes it, in the teams shape with [team].
  static void modelHasRoles(
    Blueprint table, {
    String? team,
    Object? teamDefault,
  }) => _modelHas(
    table,
    pivot: 'role_id',
    parent: 'roles',
    primary: 'model_has_roles_role_model_type_primary',
    team: team,
    teamDefault: teamDefault,
  );

  static void _modelHas(
    Blueprint table, {
    required String pivot,
    required String parent,
    required String primary,
    required String? team,
    required Object? teamDefault,
  }) {
    final name = table.table;
    table.unsignedBigInteger(pivot);
    table.string('model_type');
    table.unsignedBigInteger('model_id');
    table.index([
      'model_id',
      'model_type',
    ], name: '${name}_model_id_model_type_index');
    table.foreign([pivot]).references('id').on(parent).cascadeOnDelete();
    if (team != null) {
      final column = table.unsignedBigInteger(team);
      if (teamDefault != null) {
        column.defaultTo(teamDefault);
      }
      table.index([team], name: '${name}_team_foreign_key_index');
    }
    table.primary([?team, pivot, 'model_id', 'model_type'], name: primary);
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    for (final table in [
      'role_has_permissions',
      'model_has_roles',
      'model_has_permissions',
      'roles',
      'permissions',
    ]) {
      await schema.dropIfExists(table);
    }
  }
}

/// Spatie's `add_teams_fields` migration (`php artisan
/// permission:setup-teams`): gives tables made without teams the team
/// column, while `PERMISSION_TEAMS` is on. Roles already made become global
/// (a null team); roles and permissions already given go to team `1`, the
/// pivots' column default, as Spatie's migration leaves them: move them
/// with an `UPDATE` when the first team has another key.
///
/// A table that has the column already is left alone, so it does nothing
/// on tables made in the teams shape, or upgraded by Spatie's own
/// migration, and nothing at all while teams are off. A primary key cannot
/// be changed in place on every database, so each pivot is copied into a
/// new table of the teams shape, with Spatie's names: the old one is first
/// renamed `<table>_before_teams` and dropped once its rows are copied.
final class AddPermissionTeamFields extends Migration {
  /// The migration adding the team column, as Spatie's.
  const AddPermissionTeamFields();

  @override
  String get name => '2026_12_20_000000_add_teams_fields';

  @override
  Future<void> up(SchemaBuilder schema) async {
    final config = _config();
    if (!config.teams) {
      return;
    }
    final team = config.teamForeignKey;
    if (!await schema.hasColumn('roles', team)) {
      await schema.table('roles', (table) {
        table.unsignedBigInteger(team).nullable();
        table.index([team], name: 'roles_team_foreign_key_index');
        table.dropUnique('roles_name_guard_name_unique');
        table.unique([team, 'name', 'guard_name']);
      });
    }
    for (final (pivot, shape) in [
      ('model_has_permissions', CreatePermissionTables.modelHasPermissions),
      ('model_has_roles', CreatePermissionTables.modelHasRoles),
    ]) {
      await _upgrade(schema, pivot, team, shape);
    }
  }

  static Future<void> _upgrade(
    SchemaBuilder schema,
    String pivot,
    String team,
    void Function(Blueprint table, {String? team, Object? teamDefault}) shape,
  ) async {
    final before = '${pivot}_before_teams';
    if (!await schema.hasTable(before)) {
      if (await schema.hasColumn(pivot, team)) {
        return;
      }
      await _freeNames(schema, pivot, before);
    }
    // A run stopped after the rename: the copy is made again.
    await schema.dropIfExists(pivot);
    await schema.create(
      pivot,
      (table) => shape(table, team: team, teamDefault: 1),
    );
    final g = schema.grammar;
    final key = pivot == 'model_has_roles' ? 'role_id' : 'permission_id';
    final columns = [key, 'model_type', 'model_id'].map(g.wrap).join(', ');
    await DB.statement(
      'INSERT INTO ${g.wrap(pivot)} ($columns) '
      'SELECT $columns FROM ${g.wrap(before)}',
    );
    await schema.drop(before);
  }

  /// Renames [pivot] to [before], first freeing the names its copy takes
  /// that the schema, not the table, holds: the index (PostgreSQL and
  /// SQLite), the foreign key (MySQL and MariaDB) and the primary key
  /// (PostgreSQL, whose constraint is renamed after the table).
  static Future<void> _freeNames(
    SchemaBuilder schema,
    String pivot,
    String before,
  ) async {
    final g = schema.grammar;
    final mysql = g.dialect == .mysql || g.dialect == .mariadb;
    await schema.table(pivot, (table) {
      table.dropIndex('${pivot}_model_id_model_type_index');
      if (mysql) {
        table.dropForeign([
          pivot == 'model_has_roles' ? 'role_id' : 'permission_id',
        ]);
      }
    });
    await schema.rename(pivot, before);
    if (g.dialect == .postgres) {
      final primary = await DB.select(
        "SELECT conname FROM pg_constraint WHERE contype = 'p' "
        'AND conrelid = ?::regclass',
        [g.wrap(before)],
      );
      for (final row in primary) {
        await DB.statement(
          'ALTER TABLE ${g.wrap(before)} RENAME CONSTRAINT '
          '${g.wrap('${row['conname']}')} TO ${g.wrap('${before}_pkey')}',
        );
      }
    }
  }

  @override
  Future<void> down(SchemaBuilder schema) async {}
}
