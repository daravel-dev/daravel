<!-- source: permissions.md sha256:241cc0bf4d9f -->
# Role dan permission

`daravel_permission` menyimpan role dan permission di database, di lima
tabel milik [spatie/laravel-permission](https://spatie.be/docs/laravel-permission)
v6, sehingga aplikasi Laravel yang memakai Spatie dan aplikasi Daravel bisa
berbagi data itu: role yang diberikan salah satunya terlihat oleh yang lain.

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

`CreatePermissionTables` membuat `roles`, `permissions`, `model_has_roles`,
`model_has_permissions`, dan `role_has_permissions` dengan kolom, key, dan
nama index dari Spatie, dan tidak melakukan apa pun bila `permissions` sudah
ada, sehingga database yang sudah menjalankan migration Spatie tetap
memakainya.

## Model

```dart
final class User extends Model with AuthenticatableModel, HasRoles {
  // ...
}
```

Assignment disimpan dengan morph class model (`App\Models\User` secara
default), sama seperti cara Laravel menyimpannya.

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

`syncRoles` mengganti role-nya; `removeRole` dan `revokePermissionTo`
mencabutnya:

<!-- include: packages/daravel_permission/test/guide_examples_test.dart#permission-api-change -->
```dart
await user.syncRoles(['editor']); // replaces the roles
await user.removeRole('editor');
await user.revokePermissionTo('posts.publish');
```
<!-- /include -->

Seperti di Spatie, role atau permission harus ada sebelum diberikan:
`assignRole` melempar `RoleDoesNotExist` dan `givePermissionTo` melempar
`PermissionDoesNotExist` untuk nama yang tidak ada barisnya.
`hasPermissionTo` juga melempar `PermissionDoesNotExist` untuk permission
yang tidak mungkin dimiliki siapa pun (salah ketik), sedangkan
`checkPermissionTo` menjawab `false`. `Role.create` menolak duplikat
(`RoleAlreadyExists`), dan role dari guard lain tidak bisa diberikan
(`GuardDoesNotMatch`); pesannya sama dengan pesan Spatie.

## Guard

Role dan permission dimiliki oleh sebuah guard (`guard_name`). Nilainya
`web` kecuali `PERMISSION_GUARD` menentukan lain, karena itulah nama yang
dipakai aplikasi Laravel, sehingga barisnya cocok. Model dengan guard lain
meng-override-nya:

```dart
final class Admin extends Model with AuthenticatableModel, HasRoles {
  @override
  String get guardName => 'admin';
}

await Role.create('admin', guard: 'admin');
```

## Gate dan middleware

`withPermissions()` menambahkan hook gate, seperti `Gate::before` milik
Spatie: permission yang dimiliki user membuat `Gate.allows('posts.edit')`,
middleware `Mw.can('posts.edit')`, dan `authorize()` lolos, sedangkan
ability lain diteruskan ke definisi gate dan policy Anda.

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

Nama-namanya dipisah dengan `|` (salah satunya cukup); setelah koma
menyusul guard auth (`role:admin,token`). Penolakan berupa 403 dengan pesan
dari Spatie:

```json
{"message": "User does not have the right roles."}
```

`PERMISSION_DISPLAY_ROLE_IN_EXCEPTION` dan
`PERMISSION_DISPLAY_PERMISSION_IN_EXCEPTION` menambahkan nama-namanya ke
pesan.

`PERMISSION_SUPER_ADMIN_ROLE=root` membuat sebuah role lolos semua
pengecekan gate, pola yang didokumentasikan Spatie; secara default mati.

## Wildcard

Dengan `PERMISSION_WILDCARD=true` (`enable_wildcard_permission` dari
Spatie), permission dicocokkan per bagian:

| Diberikan | Mencakup |
| :-- | :-- |
| `posts.*` atau `posts` | `posts.edit`, `posts.edit.own` |
| `posts.edit,delete` | `posts.edit`, `posts.delete` |
| `posts.*.own` | `posts.edit.own`, bukan `posts.edit.all` |

## Cache

Role dan permission sebuah model disimpan di memori setelah pengecekan
pertama, sehingga pengecekan cukup berupa lookup set, bukan tiga query.
Perubahan lewat Daravel (`assignRole`, `givePermissionTo`, perintah CLI,
...) langsung berlaku di isolate-nya dan, diteruskan lewat coordinator, di
worker isolate lain pada server itu begitu pesannya tiba; proses lain di
mesin yang sama membaca versi bersama dalam satu detik; dengan cache store
yang dibagi antarserver (`CACHE_STORE=database` atau `redis`), di semua
server.
Perubahan yang dibuat aplikasi Laravel terlihat dalam
`PERMISSION_CACHE_TTL` (5 menit).

## Perintah

Tambahkan ke `bootstrap/commands.dart`, dari library tersendiri sehingga
server tidak ikut mengompilasi CLI:

```dart
import 'package:daravel_permission/commands.dart';

final List<CommandFactory> commands = [...permissionCommands];
```

| Perintah | Kegunaan |
| :-- | :-- |
| `permission:create-role <name> [--guard] [--permissions=a,b]` | Membuat role, dan memberinya permission |
| `permission:create-permission <name> [--guard]` | Membuat permission |
| `permission:assign <id> <role> [--model] [--guard]`, `permission:revoke ...` | Memberi atau mencabut role (`--model` adalah tipe yang disimpan, default `App\Models\User`) |
| `permission:show [--guard]` | Role terhadap permission |
| `permission:cache-reset` | Melupakan role dan permission yang di-cache |

## Bersama Laravel

`bench/interop/permission.sh` menjalankan Laravel 12 dengan
spatie/laravel-permission 6 dan Daravel di satu database: Laravel
menjalankan migration dan memberi role, Daravel membacanya, Daravel memberi
role, lalu Laravel membacanya (`hasRole`, `can`). Teams
(`permission.teams`) dan key model UUID belum didukung.

## Padanan Laravel

Bagian lain dari Laravel yang ikut didukung, beserta API yang bisa dicari di pub.dev.

| Laravel | Daravel | API | Catatan |
| :-- | :-- | :-- | :-- |
| `Route::middleware('role:admin\|editor')` | `.middleware(['role:admin\|editor'])` | `RoleMiddleware` | Juga `permission:` dan `role_or_permission:`, dengan pesan 403 dari Spatie. |
| `php artisan permission:show` | `dartisan permission:show` | `PermissionShowCommand` |  |
| `app(PermissionRegistrar::class)->forgetCachedPermissions()` | `await PermissionRegistrar.current.forgetCachedPermissions()` | `PermissionRegistrar.forgetCachedPermissions` |  |
