import 'dart:io';

import 'package:args/command_runner.dart' show UsageException;
import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';

import 'exceptions.dart';
import 'model_ids.dart';
import 'models.dart';
import 'morph_types.dart';
import 'registrar.dart';

/// The `permission:*` commands, for `bootstrap/commands.dart`:
///
/// ```dart
/// final List<CommandFactory> commands = [...permissionCommands];
/// ```
const List<CommandFactory> permissionCommands = [
  PermissionCreateRoleCommand.new,
  PermissionCreatePermissionCommand.new,
  PermissionAssignCommand.new,
  PermissionRevokeCommand.new,
  PermissionShowCommand.new,
  PermissionCacheResetCommand.new,
];

String? _guard(DaravelCommand command) =>
    command.argResults?['guard'] as String?;

const String _teamHelp =
    'The team, with PERMISSION_TEAMS on (its key, in decimal digits).';

/// Sets the team `--team` names for the rest of the command: a key in
/// decimal digits, as the team columns hold (not `0x7`, `+7` or `7-west`,
/// which a database might read as another team).
/// False, once it has said so, with teams off: the command is to change nothing.
bool _team(DaravelCommand command) {
  final team = command.argResults?['team'] as String?;
  if (team != null) {
    if (!PermissionRegistrar.current.teams) {
      stderr.writeln(
        'PERMISSION_TEAMS is off: --team has no effect, and what is given or '
        'made holds everywhere. Turn teams on, or leave --team out. Nothing '
        'was changed.',
      );
      return false;
    }
    if (!RegExp(r'^[0-9]{1,18}$').hasMatch(team)) {
      command.usageException(
        '--team takes a team key in decimal digits; got "$team".',
      );
    }
    PermissionRegistrar.current.setPermissionsTeamId(int.parse(team));
  }
  return true;
}

/// `permission:create-role <name> [--guard] [--permissions=a,b] [--team]`
/// (Spatie's `permission:create-role`). With `PERMISSION_TEAMS` on, the
/// role belongs to `--team`, or is global without it. With `--team` it
/// finds or creates that team's own role only: a global role of that name
/// is never the one given the permissions, and since a team cannot take a
/// global role's name, the command then fails without changing anything.
final class PermissionCreateRoleCommand extends DaravelCommand {
  /// The `dartisan permission:create-role` command.
  PermissionCreateRoleCommand(super.createApp) {
    argParser
      ..addOption('guard', help: 'The guard (default: PERMISSION_GUARD).')
      ..addOption(
        'permissions',
        help: 'Comma-separated permissions to give it (created if missing).',
      )
      ..addOption('team', help: _teamHelp);
  }

  @override
  String get name => 'permission:create-role';

  @override
  String get description => 'Creates a role (and gives it permissions).';

  @override
  Future<int> run() => withApp((app) async {
    final name = argResults!.rest.firstOrNull;
    if (name == null) {
      stderr.writeln('Usage: dartisan permission:create-role <name>');
      return 64;
    }
    if (!_team(this)) {
      return 1;
    }
    final registrar = PermissionRegistrar.current;
    final guard = _guard(this) ?? registrar.config.guard;
    final Role role;
    if (registrar.teams && argResults!['team'] != null) {
      final team = registrar.getPermissionsTeamId();
      Future<Role?> own() => Role.query()
          .where('name', name)
          .where('guard_name', guard)
          .where(registrar.teamsKey, team)
          .first();
      Role? found = await own();
      if (found == null) {
        try {
          found = await Role.create(name, guard: guard, team: team);
        } on RoleAlreadyExists {
          // The team's own, when another request made it since.
          found = await own();
        }
      }
      if (found == null) {
        stderr.writeln(
          'Role `$name` (guard `$guard`) is a global role, and team $team '
          'has none of its own: a team cannot take the name of a global '
          'role. Nothing was changed.',
        );
        return 1;
      }
      role = found;
    } else {
      role = await Role.findOrCreate(name, guard: guard);
    }
    final permissions = [
      for (final permission
          in (argResults!['permissions'] as String? ?? '').split(','))
        if (permission.trim().isNotEmpty)
          await Permission.findOrCreate(
            permission.trim(),
            guard: role.guardName,
          ),
    ];
    if (permissions.isNotEmpty) {
      await role.givePermissionTo(permissions);
    }
    stdout.writeln('Role `${role.name}` (guard `${role.guardName}`) ready.');
    return 0;
  });
}

/// `permission:create-permission <name> [--guard]`.
final class PermissionCreatePermissionCommand extends DaravelCommand {
  /// The `dartisan permission:create-permission` command.
  PermissionCreatePermissionCommand(super.createApp) {
    argParser.addOption(
      'guard',
      help: 'The guard (default: PERMISSION_GUARD).',
    );
  }

  @override
  String get name => 'permission:create-permission';

  @override
  String get description => 'Creates a permission.';

  @override
  Future<int> run() => withApp((app) async {
    final name = argResults!.rest.firstOrNull;
    if (name == null) {
      stderr.writeln('Usage: dartisan permission:create-permission <name>');
      return 64;
    }
    final permission = await Permission.findOrCreate(name, guard: _guard(this));
    stdout.writeln(
      'Permission `${permission.name}` (guard `${permission.guardName}`) ready.',
    );
    return 0;
  });
}

abstract base class _AssignmentCommand extends DaravelCommand {
  _AssignmentCommand(super.createApp) {
    argParser
      ..addOption('guard', help: 'The guard (default: PERMISSION_GUARD).')
      ..addOption(
        'model',
        defaultsTo: r'App\Models\User',
        help: 'The model, by its class or its alias in the morph map.',
      )
      ..addOption('team', help: _teamHelp)
      ..addFlag(
        'id',
        negatable: false,
        help:
            'Read <role> as the role\'s id: a global role that a team role '
            'of its name shadows is then named too.',
      );
  }

  /// Applies the change, with `PERMISSION_TEAMS` on in [team] (the current
  /// one when null); how many assignments it added or removed.
  Future<int> apply(String type, Object id, Role role, {Object? team});

  /// The key that [text] names: a number in decimal digits, or a text such
  /// as a uuid. Not `0x7`, `+7` or `-7`, which Dart reads as a number, and
  /// so as another key than the one that was meant. `007` is a text: another
  /// key than `7` where keys are texts.
  Object _key(String text) {
    final number = int.tryParse(text);
    if (number != null && !RegExp(r'^[0-9]+$').hasMatch(text)) {
      throw UsageException(
        'A key is given in decimal digits; got "$text".',
        usage,
      );
    }
    return number != null && '$number' == text ? number : text;
  }

  /// What to say when [apply] changed nothing; null when that is fine.
  String? unchanged(String type, Object id, Role role, {Object? team}) => null;

  @override
  Future<int> run() => withApp((app) async {
    final [id, roleName] = argResults!.rest.length == 2
        ? argResults!.rest
        : (throw UsageException('Expected <model-id> <role>.', usage));
    if (!_team(this)) {
      return 1;
    }
    final registrar = PermissionRegistrar.current;
    // Read once: the role is looked up and the change made in one team.
    final team = registrar.teams ? registrar.getPermissionsTeamId() : null;
    if (registrar.teams && team == null) {
      stderr.writeln(
        'PERMISSION_TEAMS is on: give the team with --team. Nothing was '
        'changed.',
      );
      return 1;
    }
    final Role role;
    if (argResults!['id'] == true) {
      final roleId = _key(roleName);
      if (roleId is! int) {
        throw UsageException('--id needs a role id, not $roleName.', usage);
      }
      role = await Role.findById(roleId, guard: _guard(this));
    } else {
      role = await Role.findByName(roleName, guard: _guard(this));
    }
    final type = argResults!['model'] as String;
    final model = _key(id);
    if (!await canHoldModelId('model_has_roles', model)) {
      stderr.writeln(
        'Not a key that model_has_roles can hold: $id. Its column model_id '
        'holds whole numbers. Nothing was changed.',
      );
      return 1;
    }
    final changed = await apply(type, model, role, team: team);
    await PermissionRegistrar.current.forgetCachedPermissions();
    if (changed == 0) {
      if (unchanged(type, model, role, team: team) case final message?) {
        stderr.writeln(message);
        return 1;
      }
    }
    stdout.writeln('Done.');
    return 0;
  });
}

/// `permission:assign <model-id> <role> [--model] [--guard] [--team]`; with
/// `PERMISSION_TEAMS` on, in `--team`, which it needs.
final class PermissionAssignCommand extends _AssignmentCommand {
  /// The `dartisan permission:assign` command.
  PermissionAssignCommand(super.createApp);

  @override
  String get name => 'permission:assign';

  @override
  String get description => 'Gives a role to a model (a user by default).';

  @override
  Future<int> apply(String type, Object id, Role role, {Object? team}) {
    final registrar = PermissionRegistrar.current;
    final stored = morphTypesOf(type).first;
    if (Relation.requiresMorphMap && Relation.morphedModel(stored) == null) {
      throw StateError('No morph map defined for model [$type].');
    }
    return insertPivot('model_has_roles', {
      'role_id': role.id,
      'model_type': stored,
      'model_id': id,
      if (registrar.teams)
        registrar.teamsKey: team ?? registrar.assignmentTeam(),
    });
  }
}

/// `permission:revoke <model-id> <role> [--model] [--guard] [--team]`; with
/// `PERMISSION_TEAMS` on, in `--team` only, which it needs.
final class PermissionRevokeCommand extends _AssignmentCommand {
  /// The `dartisan permission:revoke` command.
  PermissionRevokeCommand(super.createApp);

  @override
  String get name => 'permission:revoke';

  @override
  String get description => 'Takes a role away from a model.';

  @override
  String? unchanged(String type, Object id, Role role, {Object? team}) {
    final registrar = PermissionRegistrar.current;
    final scope = role.teamId == null
        ? 'global role'
        : 'role of team ${role.teamId}';
    return 'Role `${role.name}` (id ${role.id}, $scope) is not assigned to '
        '$type $id${registrar.teams ? ' in team ${team ?? registrar.getPermissionsTeamId()}' : ''}. '
        'Nothing was removed; name a role by its id with --id.';
  }

  @override
  Future<int> apply(String type, Object id, Role role, {Object? team}) {
    final registrar = PermissionRegistrar.current;
    final query = DB
        .table('model_has_roles')
        .where('role_id', role.id)
        .whereIn('model_type', morphTypesOf(type))
        .where('model_id', id);
    if (registrar.teams) {
      query.where(registrar.teamsKey, team ?? registrar.assignmentTeam());
    }
    return query.delete();
  }
}

/// `permission:show [--guard]`: roles against permissions, as Spatie's.
/// With `PERMISSION_TEAMS` on, a team's role is shown with its team
/// (`editor (team 2)`), so that two teams' roles of one name stay apart.
final class PermissionShowCommand extends DaravelCommand {
  /// The `dartisan permission:show` command.
  PermissionShowCommand(super.createApp) {
    argParser.addOption('guard', help: 'Only this guard.');
  }

  @override
  String get name => 'permission:show';

  @override
  String get description => 'Shows which role has which permission.';

  @override
  Future<int> run() => withApp((app) async {
    final guard = _guard(this);
    final guards = guard != null
        ? [guard]
        : [
            for (final row
                in await DB
                    .table('roles')
                    .select(['guard_name'])
                    .distinct()
                    .orderBy('guard_name')
                    .get())
              '${row['guard_name']}',
          ];
    for (final name in guards) {
      final roles = await Role.query()
          .where('guard_name', name)
          .orderBy('name')
          .orderBy('id')
          .get();
      String label(Role role) => switch (role.teamId) {
        null => role.name,
        final team => '${role.name} (team $team)',
      };
      final permissions = [
        for (final row
            in await DB
                .table('permissions')
                .where('guard_name', name)
                .orderBy('name')
                .select(['name'])
                .get())
          '${row['name']}',
      ];
      final granted = {
        for (final role in roles)
          role.id: (await role.permissionNames()).toSet(),
      };
      stdout.writeln('Guard: $name');
      final width = [
        'Permission'.length,
        ...permissions.map((p) => p.length),
      ].reduce((a, b) => a > b ? a : b);
      stdout.writeln(
        '${'Permission'.padRight(width)}  ${roles.map(label).join('  ')}',
      );
      for (final permission in permissions) {
        final marks = [
          for (final role in roles)
            (granted[role.id]!.contains(permission) ? '✔' : '·').padRight(
              label(role).length,
            ),
        ];
        stdout.writeln('${permission.padRight(width)}  ${marks.join('  ')}');
      }
      stdout.writeln();
    }
    return 0;
  });
}

/// `permission:cache-reset`: forgets the cached roles and permissions of
/// every isolate.
final class PermissionCacheResetCommand extends DaravelCommand {
  /// The `dartisan permission:cache-reset` command.
  PermissionCacheResetCommand(super.createApp);

  @override
  String get name => 'permission:cache-reset';

  @override
  String get description => 'Forgets the cached roles and permissions.';

  @override
  Future<int> run() => withApp((app) async {
    await PermissionRegistrar.current.forgetCachedPermissions();
    stdout.writeln('Permission cache flushed.');
    return 0;
  });
}
