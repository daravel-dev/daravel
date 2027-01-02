import 'package:daravel/daravel.dart';
import 'package:meta/meta.dart';

import 'config.dart';
import 'model_ids.dart';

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

/// The unique index that keeps a global role's name unique for its guard.
const String _globalRoleUnique = 'roles_global_role_names_unique';

/// Whether [name] is [_globalRoleUnique] as [dialect] compares index
/// names: SQLite, MySQL and MariaDB without case.
bool _isGlobalRoleUniqueName(String name, SqlDialect dialect) =>
    dialect == .postgres
    ? name == _globalRoleUnique
    : name.toLowerCase() == _globalRoleUnique;

/// The column some servers keep [_globalRoleUnique] on: 1 for a global
/// role, null for a team's.
const String _globalRoleColumn = 'global_role';

/// Throws, before any table is made or changed, when the team column is
/// named [_globalRoleColumn]: MariaDB, and MySQL before 8.0.13, keep the
/// unique index of the global role names on a generated column of that
/// name, and they commit each schema change, so a refusal once the tables
/// are under way would leave them half made.
void _refuseTeamNamedGlobalRole(String team) {
  // MySQL and MariaDB compare column names without case.
  if (team.toLowerCase() == _globalRoleColumn) {
    throw StateError(
      'PERMISSION_TEAM_FOREIGN_KEY is $_globalRoleColumn, the name of the '
      'column some databases keep the unique index of the global role names '
      'on: choose another name for the team column. Nothing was changed.',
    );
  }
}

bool _sameParts(List<String?> a, List<String?> b) {
  if (a.length != b.length) {
    return false;
  }
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) {
      return false;
    }
  }
  return true;
}

/// The words of SQL these expressions are made of. A keyword stays a
/// keyword: `IS NULL` is not `IS "NULL"`, a column of that name.
const Set<String> _sqlKeywords = {
  'case',
  'when',
  'then',
  'else',
  'end',
  'is',
  'not',
  'null',
  'and',
  'or',
  'isnull',
};

/// The words, numbers and punctuation of a role index expression. Only
/// PostgreSQL keeps the case of a quoted name.
List<String> _sqlTokens(String sql, SqlDialect dialect) {
  final quote = dialect.isMySqlFamily ? '`' : '"';
  final pattern = RegExp(
    '$quote(?:$quote$quote|[^$quote])*$quote|'
    r'([a-zA-Z_][a-zA-Z_0-9$]*)|[0-9]+|\S',
  );
  final tokens = <String>[];
  for (final match in pattern.allMatches(sql)) {
    final token = match[0]!;
    if (token.startsWith(quote)) {
      tokens.add(dialect == .postgres ? token : token.toLowerCase());
    } else if (match[1] != null) {
      final word = token.toLowerCase();
      tokens.add(_sqlKeywords.contains(word) ? word : '$quote$word$quote');
    } else {
      tokens.add(token);
    }
  }

  // Strip a pair only when it encloses the whole expression.
  var start = 0;
  var end = tokens.length;
  while (end - start >= 2 && tokens[start] == '(' && tokens[end - 1] == ')') {
    var depth = 0;
    for (var i = start; i < end - 1; i++) {
      if (tokens[i] == '(') {
        depth++;
      } else if (tokens[i] == ')') {
        depth--;
      }
      if (depth == 0) {
        return tokens.sublist(start, end);
      }
    }
    start++;
    end--;
  }
  return tokens.sublist(start, end);
}

/// Whether [actual] is the predicate or key expression for [team] as
/// the server writes it back. MySQL 5.7 writes `isnull(x)` for `x IS NULL`.
@visibleForTesting
bool matchesGlobalRoleSql(String actual, String team, SqlDialect dialect) {
  final name = SchemaGrammar.forDialect(dialect).wrap(team);
  final tokens = _sqlTokens(actual, dialect);
  bool matches(String sql) => _sameParts(tokens, _sqlTokens(sql, dialect));
  if (!dialect.isMySqlFamily) {
    return matches('$name is null');
  }
  return matches('case when $name is null then 1 end') ||
      matches('case when ($name is null) then 1 end') ||
      matches('case when isnull($name) then 1 end') ||
      matches('case when (isnull($name)) then 1 end');
}

/// Whether `roles` has a column [_globalRoleColumn] in any case, as MySQL
/// and MariaDB match column names.
Future<bool> _hasGlobalRoleColumn() async => (await DB.select(
  'SELECT COLUMN_NAME AS name FROM information_schema.COLUMNS '
  'WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ? '
  'AND LOWER(COLUMN_NAME) = ?',
  ['roles', _globalRoleColumn],
)).isNotEmpty;

/// Whether `roles`' column [_globalRoleColumn] is the generated one
/// [_globalRoleNamesUnique] makes: 1 for a global role, null for a team's.
Future<bool> _isGlobalRoleColumn(String team) async {
  final rows = await DB.select(
    'SELECT GENERATION_EXPRESSION AS expression '
    'FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = DATABASE() '
    'AND TABLE_NAME = ? AND LOWER(COLUMN_NAME) = ?',
    ['roles', _globalRoleColumn],
  );
  // Only a generated column has an expression. MySQL keeps
  // `(case when (`team_id` is null) then 1 end)`, MariaDB
  // `case when `team_id` is null then 1 end`.
  return rows.length == 1 &&
      matchesGlobalRoleSql('${rows.single['expression'] ?? ''}', team, .mysql);
}

/// Whether [index] of `roles` is the global role names index
/// [_globalRoleNamesUnique] makes, whatever its name: unique on the name
/// and the guard of the global roles only. An index of that name made
/// otherwise (another predicate, expression or column) is not.
Future<bool> _isGlobalRoleUnique(
  SchemaBuilder schema,
  String team,
  _Index index,
) async {
  const names = ['name', 'guard_name'];
  if (!index.unique || !index.usable || index.prefixed) {
    return false;
  }
  final dialect = schema.grammar.dialect;
  if (dialect == .sqlite || dialect == .postgres) {
    return index.partial &&
        !index.collated &&
        index.hasColumns(names) &&
        matchesGlobalRoleSql(index.predicate ?? '', team, dialect);
  }
  final columns = [for (final column in index.columns) column?.toLowerCase()];
  if ((await _serverKeys()).expressionKey) {
    if (!_sameParts(columns, [null, ...names])) {
      return false;
    }
    final parts = await DB.select(
      'SELECT EXPRESSION AS expression FROM information_schema.STATISTICS '
      'WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ? AND INDEX_NAME = ? '
      'AND SEQ_IN_INDEX = 1',
      ['roles', index.name],
    );
    return parts.length == 1 &&
        matchesGlobalRoleSql(
          '${parts.single['expression'] ?? ''}',
          team,
          dialect,
        );
  }
  return _sameParts(columns, [_globalRoleColumn, ...names]) &&
      await _isGlobalRoleColumn(team);
}

/// Whether this MySQL or MariaDB server takes an expression as a key part
/// (MySQL from 8.0.13), and else whether a generated column can be made
/// invisible (MariaDB from 10.3.3).
Future<({bool expressionKey, bool invisible})> _serverKeys() async {
  final version = '${(await DB.select('SELECT VERSION() AS v')).first['v']}';
  final mariadb = version.toLowerCase().contains('mariadb');
  final number = [
    for (final part
        in RegExp(r'^(\d+)\.(\d+)\.(\d+)')
                .firstMatch(version)
                ?.groups([1, 2, 3]) ??
            ['0', '0', '0'])
      int.parse(part!),
  ];
  bool atLeast(int major, int minor, int patch) => number[0] != major
      ? number[0] > major
      : number[1] != minor
      ? number[1] > minor
      : number[2] >= patch;
  return (
    expressionKey: !mariadb && atLeast(8, 0, 13),
    invisible: mariadb && atLeast(10, 3, 3),
  );
}

/// Makes the unique index of the global roles' names (with their guard)
/// unless `roles` has it. The unique index with the team column cannot do
/// it: SQL takes no two nulls for equal, so two global roles by one name
/// pass it. A role of a team is not held to it.
///
/// PostgreSQL and SQLite index the global roles only (a partial index);
/// MySQL from 8.0.13 a key part that is 1 for a global role and null for a
/// team's; MariaDB, and MySQL before 8.0.13, a generated column of that
/// value, invisible to `SELECT *` on MariaDB.
Future<void> _globalRoleNamesUnique(SchemaBuilder schema, String team) async {
  final g = schema.grammar;
  // The indexes of this roles table (on PostgreSQL the one the search
  // path finds, by its oid): another schema's index of that name is not
  // this table's.
  final indexes = await AddPermissionTeamFields._indexes(schema, 'roles');
  for (final existing in indexes) {
    if (!_isGlobalRoleUniqueName(existing.name, g.dialect)) {
      continue;
    }
    if (await _isGlobalRoleUnique(schema, team, existing)) {
      return;
    }
    // Made otherwise under this name (another predicate, expression or
    // column), it keeps no global role name unique: made again.
    await AddPermissionTeamFields._dropUnique(schema, 'roles', existing);
  }
  final roles = g.wrap('roles');
  final index = g.wrap(_globalRoleUnique);
  final columns = '${g.wrap('name')}, ${g.wrap('guard_name')}';
  final global = 'CASE WHEN ${g.wrap(team)} IS NULL THEN 1 END';
  if (g.dialect == .sqlite || g.dialect == .postgres) {
    await DB.statement(
      'CREATE UNIQUE INDEX $index ON $roles ($columns) '
      'WHERE ${g.wrap(team)} IS NULL',
    );
    return;
  }
  final keys = await _serverKeys();
  if (keys.expressionKey) {
    await DB.statement(
      'CREATE UNIQUE INDEX $index ON $roles (($global), $columns)',
    );
    return;
  }
  final column = g.wrap(_globalRoleColumn);
  if (await _hasGlobalRoleColumn()) {
    await _refuseOtherGlobalRoleColumn(team);
  } else {
    await DB.statement(
      'ALTER TABLE $roles ADD COLUMN $column TINYINT AS ($global) VIRTUAL'
      '${keys.invisible ? ' INVISIBLE' : ''}',
    );
  }
  await DB.statement(
    'CREATE UNIQUE INDEX $index ON $roles ($column, $columns)',
  );
}

/// Throws when the `roles` column [_globalRoleColumn] is not the generated
/// one [_globalRoleNamesUnique] makes (1 for a global role, null for a
/// team's): the team column named so, or a column of the application's.
/// The unique index over it would let any number of global roles share a
/// name.
Future<void> _refuseOtherGlobalRoleColumn(String team) async {
  final generated = await _isGlobalRoleColumn(team);
  if (!generated) {
    throw StateError(
      'roles has a column $_globalRoleColumn that is not the one this '
      'migration makes for the unique index of the global role names '
      '(generated: 1 when $team is null): an index over it would let global '
      'roles share a name. Rename that column (or, when it is the team '
      'column, choose another PERMISSION_TEAM_FOREIGN_KEY) and run it again.',
    );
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
/// name) owns the tables. When some of the others are missing it throws,
/// instead of being recorded as run. Tables made without teams get them from
/// [AddPermissionTeamFields]; without it each `migrate` says so while
/// `PERMISSION_TEAMS` is on.
///
/// A rollback leaves the tables, and logs a warning, when the `migrations`
/// table also has Spatie's migration (`<timestamp>_create_permission_tables`):
/// they are that application's, with the roles in use there.
// ignore: invalid_use_of_internal_member (the framework's own)
final class CreatePermissionTables extends Migration implements KeepsTables {
  /// The migration creating the permission tables, as Spatie's.
  const CreatePermissionTables();

  @override
  String get name => '2026_10_27_000000_create_permission_tables';

  @override
  Future<void> up(SchemaBuilder schema) async {
    if (await schema.hasTable('permissions')) {
      final missing = [
        for (final table in [
          'roles',
          'model_has_permissions',
          'model_has_roles',
          'role_has_permissions',
        ])
          if (!await schema.hasTable(table)) table,
      ];
      if (missing.isNotEmpty) {
        throw StateError(
          'There is a table permissions without ${missing.join(', ')}: a run '
          'that stopped before its end (MySQL and MariaDB keep each table it '
          'made), or a table of the application by that name. Drop what the '
          'stopped run made, when it holds nothing you need, and run it '
          'again. Nothing was changed.',
        );
      }
      await _refuseWithoutForeignKeys(schema);
      return;
    }
    final config = _config();
    final teams = config.teams;
    final team = config.teamForeignKey;
    if (teams) {
      _refuseTeamNamedGlobalRole(team);
    }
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
    if (teams) {
      await _globalRoleNamesUnique(schema, team);
    }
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

  /// The columns whose name or presence Spatie's configuration decides. No
  /// `ALTER TABLE` for them: they belong in the primary keys.
  @internal
  @override
  Future<List<String>> lacking(SchemaBuilder schema) async {
    const pivots = ['model_has_permissions', 'model_has_roles'];
    Future<List<String>> without(String column, List<String> tables) async => [
      for (final table in tables)
        if (await schema.getColumns(table) case final columns
            when columns.isNotEmpty &&
                !columns.any((c) => c.name.toLowerCase() == column))
          table,
    ];

    final config = _config();
    final team = config.teamForeignKey;
    final teamless = config.teams
        ? await without(team.toLowerCase(), ['roles', ...pivots])
        : const <String>[];
    final keyless = await without('model_id', pivots);
    return [
      if (teamless.isNotEmpty)
        'PERMISSION_TEAMS is on, and these tables were made without the '
            'column [$team]: ${teamless.join(', ')}. Every look at a role or '
            'a permission fails until it is there. If Laravel uses teams '
            'already, set PERMISSION_TEAM_FOREIGN_KEY to the '
            "`team_foreign_key` of its config/permission.php. If not, list "
            'AddPermissionTeamFields after CreatePermissionTables and migrate '
            'again.',
      if (keyless.isNotEmpty)
        'These tables have no column [model_id]: ${keyless.join(', ')}. '
            'Daravel reads and writes that name, whatever '
            "`model_morph_key` in Laravel's config/permission.php says. "
            'Rename the column, there too.',
    ];
  }

  /// Throws on MySQL and MariaDB when a pivot lacks a foreign key. Laravel
  /// adds those with an `ALTER TABLE` after each `CREATE TABLE`, so its
  /// migration can stop there between with every table made. Without them
  /// a role deleted by a query leaves its rows behind.
  static Future<void> _refuseWithoutForeignKeys(SchemaBuilder schema) async {
    if (!schema.grammar.dialect.isMySqlFamily) {
      return;
    }
    final missing = <String>[];
    for (final (table, columns) in [
      ('model_has_permissions', ['permission_id']),
      ('model_has_roles', ['role_id']),
      ('role_has_permissions', ['permission_id', 'role_id']),
    ]) {
      final keyed = {
        for (final key in await schema.getForeignKeys(table))
          key.columns.join(',').toLowerCase(),
      };
      missing.addAll([
        for (final column in columns)
          if (!keyed.contains(column)) '$table.$column',
      ]);
    }
    if (missing.isNotEmpty) {
      throw StateError(
        'The permission tables are there without a foreign key on '
        "${missing.join(', ')}: a run of Laravel's migration that stopped "
        'before its end, or tables kept without foreign keys. Add them (ON '
        'DELETE CASCADE) and run it again, or, when the tables are meant to '
        'be without, leave CreatePermissionTables out of the migrations. '
        'Nothing was changed.',
      );
    }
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
    if (await _madeBy(schema) case final other?) {
      Log.warning(
        'CreatePermissionTables: the rollback leaves the tables of roles and '
        'permissions, because the migration $other has made them.',
      );
      return;
    }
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

  static final _spatie = RegExp(r'^[0-9_]+_create_permission_tables$');

  /// The migration of a Laravel application that is recorded as having made
  /// the tables, or null.
  Future<String?> _madeBy(SchemaBuilder schema) async {
    if (!await schema.hasTable(Migrator.table)) {
      return null;
    }
    final rows = await DB
        .table(Migrator.table)
        .select(['migration'])
        .where('migration', 'like', '%create_permission_tables')
        .get();
    for (final row in rows) {
      final other = '${row['migration']}';
      if (other != name && _spatie.hasMatch(other)) {
        return other;
      }
    }
    return null;
  }
}

/// Spatie's `add_teams_fields` migration (`php artisan
/// permission:setup-teams`): gives tables made without teams the team
/// column, while `PERMISSION_TEAMS` is on. Roles already made become global
/// (a null team); roles and permissions already given go to team `1`, the
/// pivots' column default, as Spatie's migration leaves them: move them
/// with an `UPDATE` when the first team has another key.
///
/// Each step is skipped when done already, so on tables made in the teams
/// shape or upgraded by Spatie's own migration it only adds the unique
/// index of the global roles' names when they lack it, and a run
/// that stopped part way (MySQL cannot roll schema changes back) is
/// finished by the next: on `roles`, the column, its index, the unique
/// index with the team and the drop of the old one (found by its columns,
/// whatever its name). The pivots keep Spatie's column default of `1`, as
/// its migration leaves them.
///
/// While teams are off it throws, before changing anything, instead of
/// being recorded as run without adding the columns: list it only when
/// turning `PERMISSION_TEAMS` on (Spatie's migration returns without a
/// word, so turning teams on later never upgrades the tables). A primary
/// key cannot
/// be changed in place on every database, so each pivot is copied into a
/// new table of the teams shape, with Spatie's names: the old one is first
/// renamed `<table>_before_teams` and dropped once its rows are copied.
/// The rows are copied, and the old table emptied, in one transaction: a
/// run stopped before its end copies them again, one stopped after finds
/// nothing left to copy, and the new table, which may already hold
/// assignments made since, is never dropped.
///
/// A rollback leaves the tables as they are, as that of Spatie's migration
/// does: it cannot know whether it made the team columns, and without them
/// an assignment of one team would hold in every other. That is so with
/// `PERMISSION_TEAMS` off too, so it warns when roles and permissions are
/// given in more than one team. The next `migrate` finds each step done.
final class AddPermissionTeamFields extends Migration {
  /// The migration adding the team column, as Spatie's.
  const AddPermissionTeamFields();

  @override
  String get name => '2026_12_20_000000_add_teams_fields';

  /// In a transaction on PostgreSQL only. MySQL and MariaDB commit at
  /// each schema change, so a transaction around the migration would end
  /// at its first one (and the copy's own transaction below would start
  /// outside it). On SQLite a `roles` table whose unique index on the name
  /// and the guard is an inline constraint is rebuilt to drop it, and a
  /// rebuild of a table that others reference with `ON DELETE CASCADE`
  /// cannot run in a transaction (SQLite cannot turn foreign keys off in
  /// one). Each step is resumable instead.
  @override
  bool get withinTransaction {
    try {
      final db = Container.current
          .make<ConfigRepository>()
          .section<DatabaseConfig>();
      final driver = db.connections[db.defaultConnection]?.driver;
      return !const {'sqlite', 'mysql', 'mariadb'}.contains(driver);
    } on Object {
      return true;
    }
  }

  @override
  Future<void> up(SchemaBuilder schema) async {
    final config = _config();
    if (!config.teams) {
      throw StateError(
        'AddPermissionTeamFields adds the team columns of PERMISSION_TEAMS, '
        'and PERMISSION_TEAMS is off: list it in the migrations only when '
        'turning teams on. Nothing was changed or recorded.',
      );
    }
    final team = config.teamForeignKey;
    _refuseTeamNamedGlobalRole(team);
    // Both pivots are checked before anything is changed: MySQL commits
    // each schema change, and a refusal for the second pivot after the
    // first was copied (and roles given its column) would leave the
    // tables half upgraded.
    for (final pivot in ['model_has_permissions', 'model_has_roles']) {
      await _refuseUnsure(schema, pivot, team);
    }
    await _refuseDuplicateGlobals(schema, team);
    await _refuseOtherGlobalRoleColumnFirst(schema, team);
    await _upgradeRoles(schema, team);
    for (final (pivot, shape) in [
      ('model_has_permissions', CreatePermissionTables.modelHasPermissions),
      ('model_has_roles', CreatePermissionTables.modelHasRoles),
    ]) {
      await _upgrade(schema, pivot, team, shape);
    }
  }

  /// Checks a `roles` column [_globalRoleColumn] before anything is
  /// changed, on a server that keeps the global role names index on it:
  /// [_globalRoleNamesUnique] checks it again, but only once the old unique
  /// index is dropped, and MySQL commits each schema change.
  static Future<void> _refuseOtherGlobalRoleColumnFirst(
    SchemaBuilder schema,
    String team,
  ) async {
    final dialect = schema.grammar.dialect;
    if ((dialect == .mysql || dialect == .mariadb) &&
        await schema.hasTable('roles') &&
        await _hasGlobalRoleColumn() &&
        !(await _serverKeys()).expressionKey) {
      await _refuseOtherGlobalRoleColumn(team);
    }
  }

  /// Gives `roles` the team column, its index and the unique index with
  /// the team, then drops the unique index on the name and the guard alone;
  /// each step on its own, skipped when done already.
  static Future<void> _upgradeRoles(SchemaBuilder schema, String team) async {
    if (!await schema.hasColumn('roles', team)) {
      await schema.table('roles', (table) {
        table.unsignedBigInteger(team).nullable();
      });
    }
    final indexes = await _indexes(schema, 'roles');
    bool has(List<String> columns, {bool unique = false}) => indexes.any(
      (index) =>
          !_isGlobalRoleUniqueName(index.name, schema.grammar.dialect) &&
          !index.partial &&
          (index.unique || !unique) &&
          index.hasColumns(columns),
    );
    if (!has([team])) {
      await schema.table('roles', (table) {
        table.index([team], name: 'roles_team_foreign_key_index');
      });
    }
    if (!has([team, 'name', 'guard_name'], unique: true)) {
      // Made before the old one goes: the names stay unique throughout.
      await schema.table('roles', (table) {
        table.unique([team, 'name', 'guard_name']);
      });
    }
    for (final old in indexes) {
      // Only the old full index prevents teams sharing a name. The
      // application may have partial indexes of its own on these columns.
      if (old.unique &&
          !old.partial &&
          old.hasColumns(['name', 'guard_name'])) {
        await _dropUnique(schema, 'roles', old);
      }
    }
    // After the drop, which on SQLite may rebuild the table.
    await _globalRoleNamesUnique(schema, team);
  }

  /// Throws, naming them, when `roles` holds a global role (a null team)
  /// twice by name and guard: the unique index of [_globalRoleNamesUnique]
  /// cannot be made over them, and which of the two holds the grants that
  /// should stay is not for the migration to guess. Nothing is deleted.
  static Future<void> _refuseDuplicateGlobals(
    SchemaBuilder schema,
    String team,
  ) async {
    // Without the team column every role becomes global, and the unique
    // index on the name and the guard has kept them apart.
    if (!await schema.hasTable('roles') ||
        !await schema.hasColumn('roles', team)) {
      return;
    }
    // Grouped by the database, as the unique index compares them: under
    // MySQL's default collation `Admin` and `admin` are one name.
    final g = schema.grammar;
    final name = g.wrap('name');
    final guard = g.wrap('guard_name');
    final global = 'FROM ${g.wrap('roles')} WHERE ${g.wrap(team)} IS NULL';
    final rows = await DB.select(
      'SELECT $name AS name, $guard AS guard $global '
      'GROUP BY $name, $guard HAVING COUNT(*) > 1 ORDER BY $name, $guard',
    );
    // The ids of each group read on their own, compared as the group was:
    // an aggregated list may be cut (MySQL's group_concat_max_len) and name
    // another role.
    const named = 20;
    final twice = <String>[];
    for (final row in rows.take(named)) {
      final ids = await DB.select(
        'SELECT ${g.wrap('id')} AS id $global AND $name = ? AND $guard = ? '
        'ORDER BY ${g.wrap('id')}',
        [row['name'], row['guard']],
      );
      twice.add(
        '${row['name']} (${row['guard']}): ids '
        '${[for (final id in ids) id['id']].join(', ')}',
      );
    }
    if (rows.length > named) {
      twice.add('and ${rows.length - named} more');
    }
    if (twice.isNotEmpty) {
      throw StateError(
        'roles holds a global role more than once (two requests created it '
        'at once, before global role names were kept unique): '
        '${twice.join('; ')}. AddPermissionTeamFields deletes none of them, '
        'since each may be given to models and grant permissions. Move the '
        'assignments (model_has_roles) and the grants (role_has_permissions) '
        'of each to the one that stays, delete the others, and run it '
        'again. Nothing was changed.',
      );
    }
  }

  /// The indexes of [table], unique ones and those behind a unique or
  /// primary key constraint included, with their columns in order.
  static Future<List<_Index>> _indexes(
    SchemaBuilder schema,
    String table,
  ) async {
    final g = schema.grammar;
    final List<Map<String, Object?>> rows;
    switch (g.dialect) {
      case .sqlite:
        final indexes = <_Index>[];
        for (final index in await DB.select(
          'PRAGMA index_list(${g.wrap(table)})',
        )) {
          final name = '${index['name']}';
          final partial = '${index['partial']}' == '1';
          final (:keys, :predicate) = await _sqliteIndexSql(name);
          final columns = await DB.select(
            'PRAGMA index_xinfo(${g.wrap(name)})',
          );
          columns.sort(
            (a, b) => (a['seqno']! as num).compareTo(b['seqno']! as num),
          );
          indexes.add(
            _Index(
              name,
              unique: '${index['unique']}' == '1',
              constraint: '${index['origin']}' != 'c',
              partial: partial,
              predicate: partial ? predicate : null,
              collated: RegExp(
                r'\bcollate\b',
                caseSensitive: false,
              ).hasMatch(keys),
              // An expression (cid -2) has no name. Keep its place.
              columns: [
                for (final column in columns)
                  if (_true(column['key'])) column['name'] as String?,
              ],
            ),
          );
        }
        return indexes;
      case .postgres:
        rows = await DB.select(
          'SELECT i.relname AS name, x.indisunique AS is_unique, '
          'c.conname IS NOT NULL AS is_constraint, '
          'x.indpred IS NOT NULL AS is_partial, '
          // Left by a CREATE INDEX CONCURRENTLY that stopped: inserts
          // ignore it.
          'x.indisvalid AND x.indisready AS is_usable, '
          'x.indexprs IS NOT NULL AS has_expressions, '
          'x.indnkeyatts AS key_count, x.indnatts AS attribute_count, '
          'pg_get_expr(x.indpred, x.indrelid) AS predicate, '
          // From 0, and null for an INCLUDE column.
          'x.indcollation[k.pos - 1] <> a.attcollation AS is_collated, '
          'a.attname AS column_name '
          'FROM pg_index x '
          'JOIN pg_class i ON i.oid = x.indexrelid '
          'LEFT JOIN pg_constraint c ON c.conindid = x.indexrelid '
          'AND c.conrelid = x.indrelid '
          'CROSS JOIN LATERAL unnest(x.indkey) WITH ORDINALITY AS k(num, pos) '
          'LEFT JOIN pg_attribute a ON a.attrelid = x.indrelid '
          'AND a.attnum = k.num '
          'WHERE x.indrelid = ?::regclass ORDER BY i.relname, k.pos',
          [g.wrap(table)],
        );
      case .mysql || .mariadb:
        rows = await DB.select(
          'SELECT INDEX_NAME AS name, NON_UNIQUE = 0 AS is_unique, '
          "INDEX_NAME = 'PRIMARY' AS is_constraint, "
          'SUB_PART IS NOT NULL AS is_prefix, '
          'COLUMN_NAME AS column_name FROM information_schema.STATISTICS '
          'WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ? '
          'ORDER BY INDEX_NAME, SEQ_IN_INDEX',
          [table],
        );
    }
    final byName = <String, _Index>{};
    for (final row in rows) {
      final name = '${row['name']}';
      final index = byName[name] ??= _Index(
        name,
        unique: _true(row['is_unique']),
        constraint: _true(row['is_constraint']),
        partial: _true(row['is_partial']),
        usable: row['is_usable'] == null || _true(row['is_usable']),
        plainColumns:
            !_true(row['has_expressions']) &&
            row['key_count'] == row['attribute_count'],
        predicate: switch (row['predicate']) {
          final String predicate => predicate,
          _ => null,
        },
        columns: [],
      );
      index.columns.add(row['column_name'] as String?);
      index.prefixed |= _true(row['is_prefix']);
      index.collated |= _true(row['is_collated']);
    }
    return [...byName.values];
  }

  /// The key parts and the `WHERE` of the SQLite index [name], as its
  /// `CREATE INDEX` was written: no keys for one of a constraint, which has
  /// none.
  static Future<({String keys, String? predicate})> _sqliteIndexSql(
    String name,
  ) async {
    final rows = await DB.select(
      "SELECT sql FROM sqlite_master WHERE type = 'index' AND name = ?",
      [name],
    );
    final sql = '${rows.firstOrNull?['sql'] ?? ''}';
    final where = RegExp(
      r'\)\s*where\b(.*)$',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(sql);
    return (
      keys: sql.substring(
        sql.indexOf('(') + 1,
        where == null ? sql.length : where.start,
      ),
      predicate: where?.group(1),
    );
  }

  static bool _true(Object? value) =>
      value == true || value == 1 || value == '1' || value == 't';

  /// Drops the unique [index] of [table]: an index on SQLite and MySQL; a
  /// constraint on PostgreSQL when it is one (Laravel's), else an index.
  /// SQLite cannot drop an inline `UNIQUE` constraint: the table is
  /// rebuilt without it.
  static Future<void> _dropUnique(
    SchemaBuilder schema,
    String table,
    _Index index,
  ) async {
    final g = schema.grammar;
    if (g is SqliteSchemaGrammar && index.constraint) {
      await _dropInlineUnique(g, table, index.name);
      return;
    }
    if (g.dialect == .postgres && index.constraint) {
      await DB.statement(
        'ALTER TABLE ${g.wrap(table)} DROP CONSTRAINT ${g.wrap(index.name)}',
      );
      return;
    }
    await schema.table(table, (blueprint) => blueprint.dropUnique(index.name));
  }

  /// The SQLite rebuilder makes indexes again from their columns alone: a
  /// partial index would lose its `WHERE`, an expression index fails it
  /// (#983). Every index made with `CREATE INDEX` is dropped and made
  /// again from its own SQL, in the rebuild's transaction.
  static Future<void> _dropInlineUnique(
    SqliteSchemaGrammar grammar,
    String table,
    String name,
  ) async {
    final db = await DB.connection();
    final rebuilder = SqliteTableRebuilder(db, grammar: grammar);
    final change = Blueprint(table, alter: true)..dropUnique(name);
    final kept = await db.select(
      'SELECT name, sql FROM sqlite_master '
      "WHERE type = 'index' AND tbl_name = ? COLLATE NOCASE "
      'AND sql IS NOT NULL',
      [table],
    );
    if (kept.isEmpty) {
      await rebuilder.rebuild(change);
      return;
    }

    // As in the rebuilder, disable cascades before the transaction and
    // check for new foreign key violations before committing it.
    final setting = await db.select('PRAGMA foreign_keys');
    final foreignKeys = _true(setting.single.values.single);
    // The table and those that reference it, each checked on its own:
    // a check of the whole database fails on any other table's mismatch.
    final checked = {
      table,
      for (final row in await db.select(
        'SELECT m.name AS name FROM sqlite_master m, '
        'pragma_foreign_key_list(m.name) f '
        "WHERE m.type = 'table' AND f.\"table\" = ? COLLATE NOCASE",
        [table],
      ))
        row['name']! as String,
    };
    Future<Map<(String, String, int), int>> violations() async => {
      if (foreignKeys)
        for (final child in checked)
          for (final row in await db.select(
            'SELECT parent, fkid, COUNT(*) AS n '
            'FROM pragma_foreign_key_check(?) GROUP BY parent, fkid',
            [child],
          ))
            (child, row['parent']! as String, row['fkid']! as int):
                row['n']! as int,
    };

    if (foreignKeys) {
      await db.execute('PRAGMA foreign_keys = OFF');
    }
    try {
      await DB.transaction(() async {
        final before = await violations();
        for (final index in kept) {
          await db.execute(
            'DROP INDEX ${grammar.wrap(index['name'] as String)}',
          );
        }
        await rebuilder.rebuild(change);
        for (final index in kept) {
          await db.execute(index['sql'] as String);
        }
        final after = await violations();
        for (final MapEntry(:key, :value) in after.entries) {
          if (value > (before[key] ?? 0)) {
            throw StateError('Rebuilding $table would break foreign keys.');
          }
        }
      });
    } finally {
      if (foreignKeys) {
        await CancellationToken.uncancellable(
          () => db.execute('PRAGMA foreign_keys = ON'),
        );
      }
    }
  }

  /// Throws when a stopped run left [pivot] in a state the migration will
  /// not guess about: the renamed copy beside a pivot without the team
  /// column, or the copy still holding rows while the new pivot was
  /// written to. [underWay] once tables may have been changed.
  static Future<void> _refuseUnsure(
    SchemaBuilder schema,
    String pivot,
    String team, {
    bool underWay = false,
  }) async {
    final before = '${pivot}_before_teams';
    final outcome = underWay
        ? 'No assignment was lost. What it changed of the tables before this '
              'stays where the database commits each change (MySQL, MariaDB, '
              'SQLite), and the next run goes on from there: keep the '
              'application from writing roles and permissions meanwhile.'
        : 'Nothing was changed.';
    if (!await schema.hasTable(before) || !await schema.hasTable(pivot)) {
      return;
    }
    if (!await schema.hasColumn(pivot, team)) {
      throw StateError(
        'Both $pivot and $before exist, and $pivot has no $team column: '
        'AddPermissionTeamFields does not know which holds the '
        'assignments. Keep the one that does, under the name $before, and '
        'run it again. $outcome',
      );
    }
    final left = await DB.table(before).count();
    if (left > 0 && await DB.table(pivot).count() > 0) {
      // The old rows were not copied (the copy empties the old table in
      // the same transaction), yet the new table holds assignments: the
      // application wrote to it since. Copying now could give back what
      // it took away since; dropping either table loses assignments.
      throw StateError(
        '$before still holds $left assignment(s) to copy, and $pivot has '
        'been written to since it was made: AddPermissionTeamFields does '
        'not merge them, since an assignment taken away from $pivot since '
        'would come back. Compare the two, move the rows of $before that '
        'should stay into $pivot (with their team), empty $before, and run '
        'it again. $outcome',
      );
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
    // Checked again here, for what was written since the check in [up].
    await _refuseUnsure(schema, pivot, team, underWay: true);
    final g = schema.grammar;
    if (!await schema.hasTable(pivot)) {
      await schema.create(pivot, (table) {
        shape(table, team: team, teamDefault: 1);
        if (g.dialect != .sqlite) {
          // Made by _ensureIndexes, once its column has the type of the
          // one it references again.
          table.foreignKeys.clear();
        }
      });
    }
    final key = pivot == 'model_has_roles' ? 'role_id' : 'permission_id';
    final parent = pivot == 'model_has_roles' ? 'roles' : 'permissions';
    await _keepColumns(schema, pivot, before, [key, 'model_type', 'model_id']);
    await _ensureIndexes(schema, pivot, team);
    // The rows are copied and the old table emptied in one transaction: a
    // stop between them leaves both as they were. A row whose role or
    // permission was deleted since (the foreign key was dropped with the
    // rename on MySQL) is not copied.
    final keys = [key, 'model_type', 'model_id'];
    final columns = keys.map(g.wrap).join(', ');
    final exists =
        'EXISTS (SELECT 1 FROM ${g.wrap(parent)} x WHERE '
        'x.${g.wrap('id')} = b.${g.wrap(key)})';
    await DB.transaction(() async {
      final orphans = (await DB.select(
        'SELECT COUNT(*) AS n FROM ${g.wrap(before)} b WHERE NOT $exists',
      )).first['n'];
      if ('$orphans' != '0') {
        Log.warning(
          'AddPermissionTeamFields: $orphans row(s) of $before name a '
          '$key that $parent no longer has; they are not copied.',
        );
      }
      await DB.statement(
        'INSERT INTO ${g.wrap(pivot)} ($columns) '
        'SELECT ${keys.map((c) => 'b.${g.wrap(c)}').join(', ')} '
        'FROM ${g.wrap(before)} b WHERE $exists',
      );
      await DB.table(before).delete();
    });
    await schema.drop(before);
  }

  /// Gives [columns] of the new [pivot] the type and the
  /// collation they have in [before]: Spatie's migration changes the table
  /// in place and leaves them so. On the columns of a new table the primary
  /// key takes two model types for one that the old key kept apart, and a
  /// longer type, or a model key that is no number, does not fit. On SQLite
  /// only a `model_id` that is a text stays one ([_keepText]): its columns
  /// take any value, but one of numbers makes `007` a 7.
  ///
  /// A [pivot] with rows, which an earlier release copied into columns of
  /// the default kind before it stopped, is not changed but refused, while
  /// [before] still says what its columns were.
  static Future<void> _keepColumns(
    SchemaBuilder schema,
    String pivot,
    String before,
    List<String> columns,
  ) async {
    final g = schema.grammar;
    if (g.dialect == .sqlite) {
      return _keepText(schema, pivot, before);
    }
    final filled = await DB.table(pivot).exists();
    Future<Map<String, String>> kinds(String table) async => {
      for (final row
          in g.dialect == .postgres
              ? await DB.select(
                  'SELECT a.attname AS name, '
                  'format_type(a.atttypid, a.atttypmod) AS type, '
                  'CASE WHEN a.attcollation <> t.typcollation THEN '
                  "quote_ident(n.nspname) || '.' || quote_ident(c.collname) "
                  'END AS collation '
                  'FROM pg_attribute a JOIN pg_type t ON t.oid = a.atttypid '
                  'LEFT JOIN pg_collation c ON c.oid = a.attcollation '
                  'LEFT JOIN pg_namespace n ON n.oid = c.collnamespace '
                  'WHERE a.attrelid = ?::regclass AND a.attnum > 0 '
                  'AND NOT a.attisdropped',
                  [g.wrap(table)],
                )
              : await DB.select(
                  'SELECT COLUMN_NAME AS name, COLUMN_TYPE AS type, '
                  'COLLATION_NAME AS collation FROM information_schema.COLUMNS '
                  'WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ?',
                  [table],
                ))
        // A collation names its character set too (MySQL and MariaDB).
        '${row['name']}'.toLowerCase(): [
          row['type'],
          if (row['collation'] case final collation?) 'COLLATE $collation',
        ].join(' '),
    };
    final had = await kinds(before);
    final has = await kinds(pivot);
    // In one statement: a long model_type may fit the primary key only
    // beside the shorter keys it was made with.
    final changes = [
      for (final column in columns)
        if (had[column] case final kind? when kind != has[column])
          g.dialect == .postgres
              ? 'ALTER COLUMN ${g.wrap(column)} TYPE $kind'
                    '${filled ? '' : ' USING NULL'}'
              : 'MODIFY ${g.wrap(column)} $kind NOT NULL',
    ];
    if (changes.isEmpty) {
      return;
    }
    final change = 'ALTER TABLE ${g.wrap(pivot)} ${changes.join(', ')}';
    if (filled) {
      throw StateError(
        '$pivot holds the assignments already, in columns of another type or '
        'collation than those of $before: an earlier release copied them and '
        'stopped before its end. Change them with "$change" and run it '
        'again; $before stays until then. That does not bring back a value '
        'that did not fit the default column: the copy may have changed it '
        "(a model_id '007' to 7, a long model_type cut), so compare $pivot "
        'with a backup from before the first run.',
      );
    }
    await DB.statement(change);
  }

  /// Makes `model_id` of the new [pivot] a text where it is one in [before].
  static Future<void> _keepText(
    SchemaBuilder schema,
    String pivot,
    String before,
  ) async {
    Future<bool> isText(String table) async =>
        (await schema.getColumns(table))
            .any((c) => c.name.toLowerCase() == 'model_id' && !holdsNumbers(c));
    if (!await isText(before) || await isText(pivot)) {
      return;
    }
    const change = "table.string('model_id', length: 36).change()";
    if (await DB.table(pivot).exists()) {
      throw StateError(
        '$pivot holds the assignments already, with a model_id of whole '
        'numbers where $before has a text: an earlier release copied them '
        "and stopped before its end, and made a model_id '007' a 7. Compare "
        '$pivot with a backup from before the first run, make the column a '
        'text ($change) and run it again; $before stays until then.',
      );
    }
    await schema.table(
      pivot,
      (table) => table.string('model_id', length: 36).change(),
    );
  }

  /// Gives [pivot] the indexes and the foreign key of its teams shape
  /// that it lacks: a run that stopped after the `CREATE TABLE` (MySQL adds
  /// them in statements of their own) left it without them.
  static Future<void> _ensureIndexes(
    SchemaBuilder schema,
    String pivot,
    String team,
  ) async {
    final key = pivot == 'model_has_roles' ? 'role_id' : 'permission_id';
    final parent = pivot == 'model_has_roles' ? 'roles' : 'permissions';
    final names = {
      for (final index in await _indexes(schema, pivot)) index.name,
    };
    final modelIndex = '${pivot}_model_id_model_type_index';
    final teamIndex = '${pivot}_team_foreign_key_index';
    // SQLite keeps the foreign keys in the CREATE TABLE itself.
    final foreign =
        schema.grammar.dialect != .sqlite &&
        !(await schema.getForeignKeys(pivot))
            .any((f) => f.columns.length == 1 && f.columns.single == key);
    if (names.contains(modelIndex) && names.contains(teamIndex) && !foreign) {
      return;
    }
    await schema.table(pivot, (table) {
      if (!names.contains(modelIndex)) {
        table.index(['model_id', 'model_type'], name: modelIndex);
      }
      if (!names.contains(teamIndex)) {
        table.index([team], name: teamIndex);
      }
      if (foreign) {
        table.foreign([key]).references('id').on(parent).cascadeOnDelete();
      }
    });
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
    // Each drop only when still there: on MySQL a run that stopped after
    // a drop, before the rename, is finished by the next.
    final index = '${pivot}_model_id_model_type_index';
    final hasIndex = (await _indexes(
      schema,
      pivot,
    )).any((i) => i.name == index);
    final foreign = mysql
        ? [
            for (final row in await DB.select(
              'SELECT CONSTRAINT_NAME AS name FROM '
              'information_schema.KEY_COLUMN_USAGE WHERE TABLE_SCHEMA = '
              'DATABASE() AND TABLE_NAME = ? AND COLUMN_NAME = ? AND '
              'REFERENCED_TABLE_NAME IS NOT NULL',
              [pivot, pivot == 'model_has_roles' ? 'role_id' : 'permission_id'],
            ))
              '${row['name']}',
          ]
        : const <String>[];
    if (hasIndex || foreign.isNotEmpty) {
      await schema.table(pivot, (table) {
        if (hasIndex) {
          table.dropIndex(index);
        }
        for (final name in foreign) {
          table.dropForeign(name);
        }
      });
    }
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

  /// Changes nothing (see the class), and says what turning teams off
  /// would join.
  @override
  Future<void> down(SchemaBuilder schema) async {
    final team = _config().teamForeignKey;
    final g = schema.grammar;
    final column = g.wrap(team);
    final given = <String, int>{};
    final teams = <String>{};
    var joined = 0;
    for (final (pivot, key) in [
      ('model_has_roles', 'role_id'),
      ('model_has_permissions', 'permission_id'),
    ]) {
      if (!await schema.hasTable(pivot) ||
          !await schema.hasColumn(pivot, team)) {
        return;
      }
      given[pivot] = await DB.table(pivot).count();
      final table = g.wrap(pivot);
      for (final row in await DB.select(
        'SELECT DISTINCT $column AS team FROM $table',
      )) {
        teams.add('${row['team']}');
      }
      final keys = [key, 'model_type', 'model_id'].map(g.wrap).join(', ');
      for (final row in await DB.select(
        'SELECT COUNT(*) AS n FROM (SELECT 1 AS one FROM $table '
        'GROUP BY $keys HAVING COUNT(*) > 1) twice',
      )) {
        joined += int.parse('${row['n']}');
      }
    }
    if (teams.length < 2) {
      return;
    }
    Log.warning(
      'AddPermissionTeamFields: the rollback changes no table. Roles and '
      'permissions are given in ${teams.length} teams (${[for (final MapEntry(:key, :value) in given.entries) '$value in $key'].join(', ')}): '
      'with PERMISSION_TEAMS off each of them holds everywhere, and $joined '
      'of them, given in more than one team to a model under one stored '
      'model_type, are one (a model stored under two, its morph alias and '
      'its class, is not counted as one). '
      'Take away what should not hold before you turn teams off.',
    );
  }
}

/// An index of a table, as [AddPermissionTeamFields] reads it.
final class _Index {
  _Index(
    this.name, {
    required this.unique,
    required this.constraint,
    this.partial = false,
    this.collated = false,
    this.usable = true,
    this.plainColumns = true,
    this.predicate,
    required this.columns,
  });

  final String name;
  final bool unique;

  /// Behind a constraint (PostgreSQL, SQLite's inline ones): not dropped
  /// as an index.
  final bool constraint;

  /// Over some rows only (a `WHERE`: PostgreSQL, SQLite).
  final bool partial;

  /// Has a collation of its own for a key part (SQLite, PostgreSQL). Without
  /// one a part compares as its column does, so an index that has one may
  /// take two names for different that the queries take for one.
  bool collated;

  /// Has the beginning of a column only for a part (`name(100)`, MySQL and
  /// MariaDB): a unique one refuses two names that begin alike.
  bool prefixed = false;

  /// The `WHERE` of a partial index, as the database writes it back.
  final String? predicate;

  /// Valid and ready (PostgreSQL): one that is not is no constraint.
  final bool usable;

  /// PostgreSQL also reports expressions and INCLUDE columns separately.
  final bool plainColumns;

  /// One entry per part, null for an expression.
  final List<String?> columns;

  bool hasColumns(List<String> names) =>
      plainColumns && _sameParts(columns, names);
}
