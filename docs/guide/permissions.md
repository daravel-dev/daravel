# Roles and permissions

`daravel_permission` keeps roles and permissions in the database, on the
five tables of [spatie/laravel-permission](https://spatie.be/docs/laravel-permission)
v6, so a Laravel application using Spatie and a Daravel application can
share them: a role given by either is seen by the other.

```bash
dart pub add daravel_permission
```

```dart
// bootstrap/app.dart
import 'package:daravel_permission/daravel_permission.dart';

Application createApp() => Application.configure(basePath: basePath)
    .withPermissions()
    .withMigrations([...migrations, const CreatePermissionTables()])
    // ...
    .create();
```

`CreatePermissionTables` creates `roles`, `permissions`, `model_has_roles`,
`model_has_permissions` and `role_has_permissions` with Spatie's columns, keys
and index names, and does nothing when `permissions` exists already, so a
database that ran Spatie's migration keeps it. A rollback leaves the tables too
when the `migrations` table has that migration
(`<timestamp>_create_permission_tables`), and otherwise drops them with their
rows. With only some of the others there (a run on MySQL that stopped part
way), it throws and names those that are missing. `dartisan migrate` says on
stderr when the tables lack a column that is read here: the team column while
`PERMISSION_TEAMS` is on ([Teams](#teams)), or `model_id`, whose name
`model_morph_key` changes in Laravel and nothing changes here.

## The model

```dart
final class User extends Model with AuthenticatableModel, HasRoles {
  // ...
}
```

Assignments are stored under the model's morph class (`App\Models\User` by
default), or its alias when `Relation.morphMap()` has one, as Laravel stores
them. Rows under the class of a model that got an alias later still count, and
`syncRoles`, `removeRole` and the like take them away too. Laravel reads the
alias alone: bring such rows over with
`UPDATE model_has_roles SET model_type = 'user' WHERE model_type = 'App\Models\User'`
(a backslash in a MySQL string is written twice), and `model_has_permissions`
likewise.

<!-- include: packages/daravel_permission/test/guide_examples_test.dart#permission-api -->
```dart
final writer = await Role.create('writer');
await Role.create('editor');
await Permission.create('posts.edit');
await Permission.create('posts.publish');
await writer.givePermissionTo('posts.edit');

await user.assignRole('writer'); // a name, a Role, an id or a list
await user.givePermissionTo('posts.publish'); // directly, without a role

await user.hasRole('writer'); // also 'admin|writer'
await user.hasAnyRole(['admin', 'writer']);
await user.hasAllRoles(['admin', 'writer']);
await user.hasPermissionTo('posts.edit'); // through a role or directly
await user.getRoleNames(); // ['writer']
await user.getAllPermissions(); // ['posts.edit', 'posts.publish']
```
<!-- /include -->

`syncRoles` replaces the roles; `removeRole` and `revokePermissionTo` take
them away:

<!-- include: packages/daravel_permission/test/guide_examples_test.dart#permission-api-change -->
```dart
await user.syncRoles(['editor']); // replaces the roles
await user.removeRole('editor');
await user.revokePermissionTo('posts.publish');
```
<!-- /include -->

`syncRoles` and `syncPermissions` run in a transaction that locks the model's
own row first, so of two for one model at the same moment the later one waits
and replaces what the other gave. A model whose table is on another connection
than the permission tables has no such lock: it may keep what both gave. So may
one that is synced on PostgreSQL in a transaction of yours with the isolation
level `REPEATABLE READ`: it does not see what was committed since it began.
On MySQL and MariaDB a sync in a transaction of yours can also keep changes of
other models waiting until you commit, so keep that transaction short.

As in Spatie, a role or a permission exists before it is given:
`assignRole` throws `RoleDoesNotExist` and `givePermissionTo`
`PermissionDoesNotExist` for a name no row has. `hasPermissionTo` throws
`PermissionDoesNotExist` too, for a permission nobody could have (a typo),
and `checkPermissionTo` answers `false` instead, as both do with wildcards on. `hasDirectPermission` and
`role.hasPermissionTo` answer `false` for such a name, where Spatie throws.
`givePermissionTo` takes ids too (`givePermissionTo(3)`). `Role.create` refuses a
duplicate (`RoleAlreadyExists`), and a role of another guard cannot be
given (`GuardDoesNotMatch`); the messages are Spatie's.

A model that you have deleted is given nothing: `assignRole`,
`givePermissionTo`, `syncRoles` and `syncPermissions` throw a
`ModelNotFoundException`, a `404` in a request. The two syncs ask the database
for the row. The other two do not: a model that was read before something else
deleted its row still gets the role, so read it again first where that can
happen.

### Keys that are texts

`CreatePermissionTables` makes `model_id` a whole number, as Spatie's migration
does. The key of a model with UUIDs, ULIDs or other texts has no place there: a
database may keep the digits it begins with, which are the key of another
model. Such a model has no roles and no permissions, the log says so once for
each table, and to give it one is an `ArgumentError`. Make the column a text in
both tables before you use `HasRoles` on it:

```dart
for (final table in ['model_has_roles', 'model_has_permissions']) {
  await schema.table(
    table,
    (t) => t.string('model_id', length: 36).change(),
  );
}
```

The models whose keys are numbers go on beside it, with the rows they have. The
rows that a model with text keys got while the column was a number stand under
a key that is not its own: delete them (`model_type` names the model) and give
its roles and permissions again.

## Guards

Roles and permissions belong to a guard (`guard_name`). It is `web` unless
`PERMISSION_GUARD` says otherwise, since that is the name a Laravel
application uses, so the rows match; `dartisan pub:add permission` writes
`PERMISSION_GUARD=web` into `.env.example`. `Role.create` and
`Permission.create` write it, and every check reads only its rows. A model
of another guard overrides it:

```dart
final class Admin extends Model with AuthenticatableModel, HasRoles {
  @override
  String get guardName => 'admin';
}

await Role.create('admin', guard: 'admin');
```

## Sharing roles with a Laravel app

A Laravel application writes each row with the guard Spatie resolves for
the model: its `$guard_name` property or `guardName()` method when it has
one; else `auth.defaults.guard` when that is one of the guards whose
provider uses the model, or the first of those; else
`auth.defaults.guard`. `Role::create` without a guard falls back to
`auth.defaults.guard`. In a default Laravel application that is `web`; in
one whose users sign in with tokens it may be `api` or `jwt`. Laravel's
spatie package defaults to `auth.defaults.guard`, while Daravel keeps
`web` in 1.x, whatever `AUTH_GUARD` is, so set `PERMISSION_GUARD` to
match: Daravel reads only the rows of its own guard. Look at the rows:

```sql
SELECT guard_name, count(*) FROM roles GROUP BY guard_name;
```

and set `PERMISSION_GUARD` to the name you find:

```dotenv
PERMISSION_GUARD=jwt
```

A wrong guard fails without saying why: `hasRole` and `can` answer
`false`, so every route behind `role:` or `permission:` answers 403,
`assignRole` throws `RoleDoesNotExist`, and the roles Daravel creates carry
a guard the Laravel application never reads. So the first check of the
configured guard, or the first lookup of one of its roles or permissions
that finds none, starts a look at the tables, once per isolate: when
`roles` or `permissions` has rows and none of them is of that guard, it
logs a warning that names the guards it found (ten at most, quoted, each
cut to 64 characters), and the one to set when it is the application's
`AUTH_GUARD`:

```text
Permission: 12 roles exist, none for guard 'web' (found: 'jwt', which is AUTH_GUARD). Set PERMISSION_GUARD=jwt, or every role check of this guard fails.
```

The look runs in the background and never delays or fails the check that
started it. Per table it is one query for a row of the configured guard
and, when there is none, one `GROUP BY guard_name` query. It runs outside
the request's database transaction; a check inside a transaction does not
start it, and a later check does. When the tables do not exist yet
(before `dartisan migrate`) or the database cannot be reached, it logs at
debug level and a check a minute later or more tries again. It is off when
`APP_ENV` is `testing`, and `PERMISSION_GUARD_CHECK` turns it on or off.
`await PermissionRegistrar.current.checkGuard()` runs it at once, in a
service provider's `boot` for example. Do not await it inside a
transaction: on SQLite its queries wait for that transaction, so it stalls
until the busy timeout (5 seconds by default) and gives up with
`SQLITE_BUSY`, logged at debug level, without a warning.

## Gates and middleware

`withPermissions()` adds a gate hook, as Spatie's `Gate::before`: a
permission the user has makes `Gate.allows('posts.edit')`, the
`Mw.can('posts.edit')` middleware and `authorize()` pass, and any other
ability goes on to your gate definitions and policies.

<!-- include: packages/daravel_permission/test/guide_examples_test.dart#permission-routes -->
```dart
// routes/api.dart
void apiRoutes(Router router) {
  final admin = AdminController();
  final posts = PostController();

  router.get('/admin', admin.index).middleware([
    Mw.auth(),
    'role:admin|editor',
  ]);
  router.post('/posts', posts.store).middleware([
    Mw.auth(),
    'permission:posts.create',
  ]);
  router.put('/posts/{id}', posts.update).middleware([
    Mw.auth(),
    'role_or_permission:admin|posts.edit',
  ]);
}
```
<!-- /include -->

The names are separated by `|` (any of them); after a comma comes an auth
guard (`role:admin,token`). A refusal is a 403 with Spatie's messages:

```json
{"message": "User does not have the right roles."}
```

`PERMISSION_DISPLAY_ROLE_IN_EXCEPTION` and
`PERMISSION_DISPLAY_PERMISSION_IN_EXCEPTION` add the names to the message.

`PERMISSION_SUPER_ADMIN_ROLE=root` lets a role pass every gate check, the
pattern Spatie documents; it is off by default.

## Wildcards

With `PERMISSION_WILDCARD=true` (Spatie's `enable_wildcard_permission`),
permissions match by parts:

| Granted | Grants |
| :-- | :-- |
| `posts.*` or `posts` | `posts.edit`, `posts.edit.own` |
| `posts.edit,delete` | `posts.edit`, `posts.delete` |
| `posts.*.own` | `posts.edit.own`, not `posts.edit.all` |

## The cache

A model's roles and permissions are kept in memory after the first check,
so a check is a set lookup instead of three queries. A change made through
Daravel (`assignRole`, `givePermissionTo`, the commands, ...) applies at
once in its isolate and, relayed through the coordinator, on the other
worker isolates of the server as soon as the message lands; every other
process of the machine reads the shared version within a second; with a
cache store shared between servers (`CACHE_STORE=database` or `redis`),
on every server. A change made by a
Laravel application shows within `PERMISSION_CACHE_TTL` (5 minutes).

Spatie keeps the list of roles and permissions in Laravel's cache for 24 hours,
so Laravel may not know a permission that was created here, or that a role lost
one. A change made through Daravel drops that list when both use one cache store
(`database` or `redis`) with the same `CACHE_PREFIX`, and Laravel keeps Spatie's
`permission.cache.key`. Otherwise run `php artisan permission:cache-reset` after
it. Which roles and permissions a
model has is read from the database each time.

Clearing the cache changes nothing in this: the shared version then gets a
new value, and each server reads roles and permissions again. While the
cache store cannot be reached, checks read the database about once a second
for each model, and a change is saved but throws the store's error, because
the other servers do not know of it yet. They do once the store is back and
a role or permission is checked on the server that made the change. After a
command that failed this way, run `dartisan permission:cache-reset`.

A change inside a transaction is told to the others once that has committed,
and a rollback tells nobody. When
[nobody knows whether it committed](database.md#when-nobody-knows-whether-it-committed),
they read again too, at once and eight more times in the next four minutes,
since the change may appear only then. These reads end with the process that
made the change.

## Teams

With `PERMISSION_TEAMS=true` (Spatie's `permission.teams`), roles and their
assignments belong to teams, for an application where one user is an
admin in one tenant and an agent in another. Off by default: without it
nothing below applies, and the tables keep their shape.

Set the current team once the tenant is known, in a middleware before the
`role:` and `permission:` middleware:

```dart
setPermissionsTeamId(tenant.id); // or the team model; Laravel's helper
await user.assignRole('agent'); // given in this team
await user.hasRole('agent'); // true in this team only
getPermissionsTeamId(); // the current team
```

The team belongs to the request, job or command that set it, so
concurrent requests never see each other's; a queued job sets its own, as
in Laravel. A request, job or command that set none has none (no team's
roles), even when the isolate has one: the isolate's team, set outside any
of them (in a test, say), is never seen inside one. `Permission.setTeamId`
and `Permission.teamId` are the same. A team key is a whole number of 0 or
more, as the team columns hold: a text of digits (`'12'`, from a route) is
read as one, and any other text, or a negative key, throws an
`ArgumentError` rather than reach the database, which could cut `'7-west'`
to `7` (and MySQL writes `-1` as `0`). The same holds for a team
given as `team:` to a check, a lookup or `Role.create`, and `--team` of
the commands takes decimal digits only (not `0x7` or `+7`). A team model
that was not saved has no key and throws an `ArgumentError` too; only
`null` means no team, or in `Role.create` and the lookups the current one.

Teams keyed by UUIDs (or any other text) are not supported yet: the team
columns are `unsignedBigInteger`, and changing the migration's column type
is not enough, since every team key is read as an integer before it
reaches a query. Map each tenant to an integer key (its row id) for now.

- `Role.create('agent')` makes a role of the current team;
  `Role.create('admin', global: true)` a global one (a null team), which
  can be given in every team; `team:` names another team. A role is found
  (`findByName`, `findById`, a name given to `assignRole`) only when it is
  global or of the current team, and a name taken by either cannot be
  created in the team again, as in Spatie. A global role's name must not
  be taken by another global role; a team may keep a role of its own by
  that name. The tables hold to it when two requests create the role at
  once: the second `Role.create` throws `RoleAlreadyExists`, and
  `findOrCreate` returns the role the other made. The one exception is a
  transaction on MariaDB 11.6 or later (`innodb_snapshot_isolation`),
  which cannot read a role committed after it began: `findOrCreate` throws
  `RoleAlreadyExists` there, so call it before the transaction.
- When the team has a role of its own by the name of a global one,
  `findByName`, `findOrCreate` and a name given to `assignRole` take the
  team's; other teams get the global one. Spatie takes whichever of the
  two the database returns first.
- `assignRole`, `givePermissionTo` and their removals and syncs change the
  current team's assignments only, the team they found when called;
  without a team set they throw, and checks hold nothing.
- `Role.findOrCreate` looks from, and creates in, the team current when it is
  called. Without a team set it does not throw: it finds or creates a global
  role, which every team can assign.
- A check (`hasRole`, `hasAllPermissions`, the gate) looks in the team
  current when it is called, for all it reads: a team set while it runs
  changes none of it. For the gate that is when `Gate.allows` (or
  `denies`, `inspect`, `authorize`, `any`) is called, before it resolves
  the user. `team:` checks in another team; a team model given there is
  read for its key once, when the check is called. The `role:`,
  `permission:` and `role_or_permission:` middleware decide in the team
  current as they are entered, for the user's roles and the gate alike; a
  scope opened inside the gate's check (a job a policy runs) reads its own
  team.
- A `Role` (or an id) given to `hasRole` and its siblings is matched by
  its id: another team's `editor`, or a global `editor` that the team's
  own role of that name shadows, is not the one held. A name is matched
  among the current team's roles and the global ones.
- What a role grants (`role_has_permissions`) is the same in every team.
- The cache keeps each model's roles per team. Inside a transaction,
  checks read the database and skip the cache, and a change tells the
  other isolates once the transaction commits: a grant rolled back is
  never cached.
- `permission:create-role`, `permission:assign` and `permission:revoke`
  take `--team=<key>`. `create-role --team` finds or creates that team's
  own role only, and fails without changing anything when the name is a
  global role's; `assign` and `revoke` fail without a team. `revoke`
  fails, saying so, when the role was not assigned: a role named by a
  team role's name is that team role, and `--id` names a role by its id
  (a global role the team role shadows).
  `permission:show` names the team of each team role (`editor (team 2)`).

The tables need the team column, `team_id` unless
`PERMISSION_TEAM_FOREIGN_KEY` names another. `CreatePermissionTables`
makes them in Spatie's teams shape while teams are on. For tables made
without teams, add `AddPermissionTeamFields` after it, Spatie's
`add_teams_fields` migration:

```dart
.withMigrations([
  ...migrations,
  const CreatePermissionTables(),
  const AddPermissionTeamFields(),
])
```

Without it, each `migrate` with teams on says on stderr that the column is
missing. List it only when turning teams on: while teams are off it throws before
changing anything, so it is not recorded as run and still upgrades the
tables once teams are on (Spatie's returns without a word, and is then
never run again). When the tables are in the teams shape already (made
so, or upgraded by Laravel), it only adds the unique index of the global
roles' names described below, if they lack it. Otherwise the roles become
global and the roles and permissions already given go to team `1`, as
with Spatie's migration: move them with an `UPDATE` when your first team
has another key. Each of `model_has_roles` and `model_has_permissions` is
copied into a new table, since a primary key cannot be changed in place
on every database; their team column keeps the default of `1` that
Spatie's migration gives it, and the other columns the type, length and
collation they had (on SQLite those of a new table). Each step is skipped when done already, so a
run that stopped part way (MySQL cannot roll a schema change back) is
finished by the next; the old unique index of `roles` is found by its
columns, whatever its name, and a new pivot left without its indexes or
foreign key gets them. A pivot's rows are copied, and the old table
emptied, in one transaction, so the new table is never dropped. When the
old table still holds rows and the new one was written to (the
application ran between the two steps), the migration stops without
changing anything: merging could give back an assignment taken away
since. Move the rows that should stay by hand, empty the old table, and
run it again. Both pivots are checked before any table is changed, so the
refusal does not come after a schema change MySQL has already committed.
Keep the application from writing roles and permissions while it runs, in
maintenance mode for example: each pivot is checked again right before its
copy, and an assignment written in between stops the migration there, with a
message that says what stays and that the next run goes on. A row whose role or permission was deleted since is not
copied, with a warning that counts them. On SQLite a unique constraint
written inline in `CREATE TABLE roles` cannot be dropped as an index, so
the table is rebuilt without it. The migration runs in a transaction on
PostgreSQL only: MySQL and MariaDB commit at each schema change, and that
rebuild cannot run in one. A rollback of `AddPermissionTeamFields` leaves the
tables as they are, as that of Spatie's migration does: the team columns, the
index below and every assignment stay, and the next `migrate` finds each step
done. What turns teams off is `PERMISSION_TEAMS`: without it nobody reads the
team, so a role given in one team holds everywhere, and the same role given to
a model in two teams is one. The rollback logs a warning that counts both when
roles or permissions are given in more than one team (a model stored under two
types, its morph alias and its class, is counted as two there); take away what
should not hold before you turn teams off. What is given from then on names no
team. On pivots that `AddPermissionTeamFields` upgraded it goes to team `1`,
the default of their team column. On pivots made with teams on, by Laravel or
by Daravel, that column has no default: PostgreSQL, MySQL and MariaDB refuse
the row, and SQLite leaves it out without an error. Give the team column of both
pivots a default first.

Spatie's unique key of `roles` with the team column lets two global roles
by one name through, since SQL takes no two nulls for equal. Both
migrations add a unique index of the global roles' names with their guard,
`roles_global_role_names_unique`, which a Laravel application writing
to the tables meets too: a partial index on PostgreSQL and SQLite, an
expression in the index on MySQL from 8.0.13, and on MariaDB, and MySQL
before 8.0.13, a generated column `global_role` (1 for a global role)
that the index covers. MariaDB keeps it out of `SELECT *`; on such an
older MySQL a role has it among its attributes, and Laravel's
`$role->replicate()` copies it, which the server refuses to insert: write
`$role->replicate(['global_role'])` there (Daravel's leaves it out by
itself for a role that has a team column). A `global_role` column
that is not that one (the application's) is refused before anything is
changed, never indexed. A team column named `global_role`
(`PERMISSION_TEAM_FOREIGN_KEY`) is refused on every database, before any
table is made. On SQLite an index by that name that names a collation of its
own (`name COLLATE BINARY`) is made again, so that it compares names as the
column does, and so is one on MySQL and MariaDB over the beginning of a name
only (`name(50)`), which refuses two names that begin alike. For teams tables that a
Laravel application made, list `AddPermissionTeamFields` too, to add it.
When `roles` already holds a global role twice, as the database compares
names (under MySQL's default collation `Admin` and `admin` are one), the
migration stops before changing anything and names each with its ids (the first 20 such names; a count of the others): it deletes none,
since either may be given and grant permissions. Move the assignments
(`model_has_roles`) and grants (`role_has_permissions`) to the one that
stays, delete the others, and run it again.

## Tables that an earlier release made

A migration that is recorded as run does not run again, so what an earlier
release left out of these tables stays out. Look at them once after the
upgrade to 1.37:

1. Run `dartisan schema:diff`. It names a missing table, a column of another
   type, and a key, an index or a foreign key that is missing or another one.
2. Compare what it does not: the collations of `model_has_roles` and
   `model_has_permissions`, with `SHOW CREATE TABLE` (MySQL, MariaDB) or `\d`
   (PostgreSQL), and with teams that `roles_global_role_names_unique` covers
   whole names (no `name(50)`) in the collation of the column.

Where `permissions` is there and another of the tables is not, or on MySQL and
MariaDB a foreign key is missing:

1. Write down the `batch` of the row
   `2026_10_27_000000_create_permission_tables` in `migrations`, and delete the
   row.
2. Run `dartisan migrate`. It names what is missing and changes nothing. Add
   that, and run it again until it names nothing: then it records the row anew.
3. Give the row its old `batch` back at once. It is the last batch until then,
   and the next `dartisan migrate:rollback` drops these tables with every role
   and permission in them.

Three cases go another way:

- `permissions` itself is missing: do not do the above, for the migration would
  make it and stop at the next table that is there. Restore the table from a
  backup, with the ids that the other tables name.
- A foreign key on PostgreSQL: the migration does not look at them there. Add a
  missing one yourself.
- `roles_global_role_names_unique` is missing or covers a part of the name:
  delete the row `2026_12_20_000000_add_teams_fields` and run
  `dartisan migrate` with `PERMISSION_TEAMS` on. It makes the index and passes
  over what is done.

A pivot column that an earlier `AddPermissionTeamFields` gave the default type
or collation is not changed back: do that with an `ALTER TABLE`.

## Configuration

| Variable | Default | |
| :-- | :-- | :-- |
| `PERMISSION_GUARD` | `web` | The `guard_name` of roles and permissions; empty is `web` too |
| `PERMISSION_GUARD_CHECK` | `true`, `false` when `APP_ENV` is `testing` | The warning of [Sharing roles with a Laravel app](#sharing-roles-with-a-laravel-app) |
| `PERMISSION_CACHE_TTL` | `5m` | How long a change made by a Laravel application takes to show |
| `PERMISSION_WILDCARD` | `false` | Spatie's `enable_wildcard_permission` |
| `PERMISSION_SUPER_ADMIN_ROLE` | none | A role that passes every gate check |
| `PERMISSION_DISPLAY_ROLE_IN_EXCEPTION` | `false` | Spatie's `display_role_in_exception` |
| `PERMISSION_DISPLAY_PERMISSION_IN_EXCEPTION` | `false` | Spatie's `display_permission_in_exception` |
| `PERMISSION_TEAMS` | `false` | Roles and their assignments belong to teams ([Teams](#teams)) |
| `PERMISSION_TEAM_FOREIGN_KEY` | `team_id` | The team column |

## Commands

Add them to `bootstrap/commands.dart`, from a library of their own so the
server does not compile the CLI:

```dart
import 'package:daravel_permission/commands.dart';

final List<CommandFactory> commands = [...permissionCommands];
```

| Command | What it does |
| :-- | :-- |
| `permission:create-role <name> [--guard] [--permissions=a,b] [--team]` | Creates a role, and gives it permissions |
| `permission:create-permission <name> [--guard]` | Creates a permission |
| `permission:assign <id> <role> [--model] [--guard] [--team] [--id]`, `permission:revoke ...` | Gives or takes a role (`--model` is the stored type, `App\Models\User` by default) |
| `permission:show [--guard]` | Roles against permissions |
| `permission:cache-reset` | Forgets the cached roles and permissions |

## With Laravel

`bench/interop/permission.sh` runs Laravel 12 with spatie/laravel-permission
6 and Daravel on one database: Laravel migrates and assigns, Daravel reads
it, Daravel assigns, Laravel reads it (`hasRole`, `can`), on tables
without teams. The teams tables are Spatie's shape and its rules (a role
given in one team, global roles with a null team), so a Laravel
application with `'teams' => true` shares them. The script does not run
that variant: `test/laravel_teams_rows_test.dart` of the package checks it
against the tables and rows that Spatie's source writes, in both directions.
Models with [keys that are texts](#keys-that-are-texts) are not run there
either.

## Laravel equivalents

More of Laravel that this works with, and the API to look up on pub.dev.

| Laravel | Daravel | API | Note |
| :-- | :-- | :-- | :-- |
| `Route::middleware('role:admin\|editor')` | `.middleware(['role:admin\|editor'])` | `RoleMiddleware` | Also permission: and role_or_permission:, with Spatie's 403 messages. |
| `php artisan permission:show` | `dartisan permission:show` | `PermissionShowCommand` |  |
| `app(PermissionRegistrar::class)->forgetCachedPermissions()` | `await PermissionRegistrar.current.forgetCachedPermissions()` | `PermissionRegistrar.forgetCachedPermissions` |  |
