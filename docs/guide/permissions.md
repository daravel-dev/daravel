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
`model_has_permissions` and `role_has_permissions` with Spatie's columns,
keys and index names, and does nothing when `permissions` exists already,
so a database that ran Spatie's migration keeps it.

## The model

```dart
final class User extends Model with AuthenticatableModel, HasRoles {
  // ...
}
```

Assignments are stored under the model's morph class (`App\Models\User` by
default), as Laravel stores them.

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

As in Spatie, a role or a permission exists before it is given:
`assignRole` throws `RoleDoesNotExist` and `givePermissionTo`
`PermissionDoesNotExist` for a name no row has. `hasPermissionTo` throws
`PermissionDoesNotExist` too, for a permission nobody could have (a typo),
and `checkPermissionTo` answers `false` instead. `Role.create` refuses a
duplicate (`RoleAlreadyExists`), and a role of another guard cannot be
given (`GuardDoesNotMatch`); the messages are Spatie's.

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

Clearing the cache changes nothing in this: the shared version then gets a
new value, and each server reads roles and permissions again. While the
cache store cannot be reached, checks read the database about once a second
for each model, and a change is saved but throws the store's error, because
the other servers do not know of it yet. They do once the store is back and
a role or permission is checked on the server that made the change. After a
command that failed this way, run `dartisan permission:cache-reset`.

Inside a transaction, checks read the database and skip the cache, and a
change is announced once the transaction commits: a grant rolled back is
never cached.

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

## Commands

Add them to `bootstrap/commands.dart`, from a library of their own so the
server does not compile the CLI:

```dart
import 'package:daravel_permission/commands.dart';

final List<CommandFactory> commands = [...permissionCommands];
```

| Command | What it does |
| :-- | :-- |
| `permission:create-role <name> [--guard] [--permissions=a,b]` | Creates a role, and gives it permissions |
| `permission:create-permission <name> [--guard]` | Creates a permission |
| `permission:assign <id> <role> [--model] [--guard]`, `permission:revoke ...` | Gives or takes a role (`--model` is the stored type, `App\Models\User` by default) |
| `permission:show [--guard]` | Roles against permissions |
| `permission:cache-reset` | Forgets the cached roles and permissions |

## With Laravel

`bench/interop/permission.sh` runs Laravel 12 with spatie/laravel-permission
6 and Daravel on one database: Laravel migrates and assigns, Daravel reads
it, Daravel assigns, Laravel reads it (`hasRole`, `can`). Teams
(`permission.teams`) and UUID model keys are not supported yet.

## Laravel equivalents

More of Laravel that this works with, and the API to look up on pub.dev.

| Laravel | Daravel | API | Note |
| :-- | :-- | :-- | :-- |
| `Route::middleware('role:admin\|editor')` | `.middleware(['role:admin\|editor'])` | `RoleMiddleware` | Also permission: and role_or_permission:, with Spatie's 403 messages. |
| `php artisan permission:show` | `dartisan permission:show` | `PermissionShowCommand` |  |
| `app(PermissionRegistrar::class)->forgetCachedPermissions()` | `await PermissionRegistrar.current.forgetCachedPermissions()` | `PermissionRegistrar.forgetCachedPermissions` |  |
