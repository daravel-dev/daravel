<!-- source: permissions.md -->
<!-- sha256:3a63307d3528 -->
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
`model_has_permissions`, dan `role_has_permissions` dengan kolom, key, dan nama
index dari Spatie, dan tidak melakukan apa pun bila `permissions` sudah ada,
sehingga database yang sudah menjalankan migration Spatie tetap memakainya.
Rollback juga membiarkan tabel-tabel itu bila tabel `migrations` mencatat
migration tersebut (`<timestamp>_create_permission_tables`), dan selain itu
menghapusnya beserta isinya. Bila hanya sebagian tabel lainnya yang ada (run di
MySQL yang berhenti di tengah), migration ini melempar error dan menyebut yang
belum ada. `dartisan migrate` menyebut di stderr bila tabelnya tidak punya kolom
yang dibaca di sini: kolom team selama `PERMISSION_TEAMS` aktif
([Teams](#teams)), atau `model_id`, yang namanya bisa diubah dengan
`model_morph_key` di Laravel, tetapi tidak di sini.

## Model
<!-- sha256:433b0e0a0e9a -->

```dart
final class User extends Model with AuthenticatableModel, HasRoles {
  // ...
}
```

Assignment disimpan dengan morph class model (`App\Models\User` secara
default), atau aliasnya jika ada di `Relation.morphMap()`, sama seperti cara
Laravel menyimpannya. Baris dengan class dari model yang baru belakangan diberi
alias tetap berlaku, dan ikut dihapus oleh `syncRoles`, `removeRole`, dan
sejenisnya. Laravel hanya membaca aliasnya: pindahkan baris itu dengan
`UPDATE model_has_roles SET model_type = 'user' WHERE model_type = 'App\Models\User'`
(di string MySQL, backslash ditulis dua kali), begitu juga
`model_has_permissions`.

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

`syncRoles` dan `syncPermissions` berjalan dalam transaksi yang lebih dulu
mengunci baris model itu sendiri, jadi dari dua sync untuk satu model pada saat
yang sama, yang belakangan menunggu lalu mengganti apa yang diberikan yang
lain. Model yang tabelnya ada di koneksi lain daripada tabel permission tidak
punya kunci itu: ia bisa tetap memegang pemberian keduanya. Begitu juga model
yang di-sync di PostgreSQL dalam transaksi Anda sendiri dengan isolation level
`REPEATABLE READ`: transaksi itu tidak melihat apa yang di-commit sejak ia
mulai. Di MySQL dan MariaDB, sync dalam transaksi Anda sendiri juga bisa
membuat perubahan pada model lain menunggu sampai Anda commit, jadi buatlah
transaksi itu singkat.

Seperti di Spatie, role atau permission harus ada sebelum diberikan:
`assignRole` melempar `RoleDoesNotExist` dan `givePermissionTo` melempar
`PermissionDoesNotExist` untuk nama yang tidak ada barisnya.
`hasPermissionTo` juga melempar `PermissionDoesNotExist` untuk permission
yang tidak mungkin dimiliki siapa pun (salah ketik), sedangkan
`checkPermissionTo` menjawab `false`, seperti keduanya bila wildcard aktif.
`hasDirectPermission` dan
`role.hasPermissionTo` menjawab `false` untuk nama seperti itu, sedangkan
Spatie melempar exception. `givePermissionTo` juga menerima id
(`givePermissionTo(3)`). `Role.create` menolak duplikat
(`RoleAlreadyExists`), dan role dari guard lain tidak bisa diberikan
(`GuardDoesNotMatch`); pesannya sama dengan pesan Spatie.

Model yang sudah Anda hapus tidak mendapat apa-apa: `assignRole`,
`givePermissionTo`, `syncRoles`, dan `syncPermissions` melempar
`ModelNotFoundException`, yaitu `404` di sebuah request. Kedua sync memeriksa
barisnya di database. Dua lainnya tidak: model yang dibaca sebelum barisnya
dihapus oleh yang lain tetap mendapat role itu, jadi baca lagi model itu lebih
dulu bila hal ini bisa terjadi.

### Key berupa teks
<!-- sha256:1c96baa12a6a -->

`CreatePermissionTables` membuat `model_id` sebagai bilangan bulat, sama seperti
migration Spatie. Key milik model yang memakai UUID, ULID, atau teks lain tidak
punya tempat di sana: database bisa menyimpan angka di awal teksnya saja, dan
itu key milik model lain. Model seperti itu tidak punya role dan permission, log
menyebutnya sekali untuk setiap tabel, dan memberinya role adalah
`ArgumentError`. Jadikan kolomnya teks di kedua tabel sebelum memakai `HasRoles`
di model itu:

```dart
for (final table in ['model_has_roles', 'model_has_permissions']) {
  await schema.table(
    table,
    (t) => t.string('model_id', length: 36).change(),
  );
}
```

Model yang key-nya angka tetap jalan di sampingnya, dengan baris yang sudah ada.
Baris yang didapat model berkey teks saat kolomnya masih angka tercatat pada key
yang bukan miliknya: hapus baris itu (`model_type` menyebut modelnya) dan
berikan lagi role dan permission-nya.

## Guard
<!-- sha256:ea1de93f943d -->

Role dan permission dimiliki oleh sebuah guard (`guard_name`). Nilainya
`web` kecuali `PERMISSION_GUARD` menentukan lain, karena itulah nama yang
dipakai aplikasi Laravel, sehingga barisnya cocok; `dartisan pub:add
permission` menulis `PERMISSION_GUARD=web` ke `.env.example`.
`Role.create` dan `Permission.create` menuliskannya, dan setiap pengecekan
hanya membaca baris miliknya. Model dengan guard lain meng-override-nya:

```dart
final class Admin extends Model with AuthenticatableModel, HasRoles {
  @override
  String get guardName => 'admin';
}

await Role.create('admin', guard: 'admin');
```

## Berbagi role dengan aplikasi Laravel
<!-- sha256:4970d0266f9b -->

Aplikasi Laravel menulis setiap baris dengan guard yang ditentukan Spatie
untuk modelnya: property `$guard_name` atau method `guardName()` model itu
bila ada; selain itu `auth.defaults.guard` bila guard itu salah satu guard
yang provider-nya memakai model tersebut, atau guard pertama di antaranya;
selain itu `auth.defaults.guard`. `Role::create` tanpa guard jatuh ke
`auth.defaults.guard`. Di aplikasi Laravel default nilainya `web`; di
aplikasi yang user-nya masuk dengan token bisa `api` atau `jwt`. Package
spatie di Laravel memakai `auth.defaults.guard` sebagai default, sedangkan
Daravel tetap memakai `web` di 1.x, apa pun isi `AUTH_GUARD`, jadi isi
`PERMISSION_GUARD` agar cocok: Daravel hanya membaca baris dari guard-nya
sendiri. Lihat barisnya:

```sql
SELECT guard_name, count(*) FROM roles GROUP BY guard_name;
```

lalu isi `PERMISSION_GUARD` dengan nama yang ditemukan:

```dotenv
PERMISSION_GUARD=jwt
```

Guard yang salah gagal tanpa memberi tahu sebabnya: `hasRole` dan `can`
menjawab `false`, sehingga setiap route di balik `role:` atau
`permission:` menjawab 403, `assignRole` melempar `RoleDoesNotExist`, dan
role yang dibuat Daravel membawa guard yang tidak pernah dibaca aplikasi
Laravel. Karena itu pengecekan pertama untuk guard yang dikonfigurasi,
atau pencarian pertama salah satu role atau permission-nya yang tidak
menemukan apa pun, memulai pemeriksaan tabel, sekali per isolate: bila
`roles` atau `permissions` punya baris tetapi tidak satu pun dari guard
itu, ia mencatat warning yang menyebut guard yang ditemukan (paling banyak
sepuluh, diberi tanda kutip, masing-masing dipotong menjadi 64 karakter),
dan guard yang perlu diisi bila guard itu adalah `AUTH_GUARD` aplikasi:

```text
Permission: 12 roles exist, none for guard 'web' (found: 'jwt', which is AUTH_GUARD). Set PERMISSION_GUARD=jwt, or every role check of this guard fails.
```

Pemeriksaan ini berjalan di latar belakang dan tidak pernah menunda atau
menggagalkan pengecekan yang memulainya. Per tabel, ia satu query untuk
mencari baris dari guard yang dikonfigurasi dan, bila tidak ada, satu
query `GROUP BY guard_name`. Ia berjalan di luar transaksi database milik
request; pengecekan di dalam transaksi tidak memulainya, dan pengecekan
berikutnya yang memulai. Bila tabelnya belum ada (sebelum `dartisan
migrate`) atau database tidak bisa dijangkau, ia mencatat di level debug
dan pengecekan satu menit kemudian atau lebih mencobanya lagi.
Pemeriksaan ini mati bila `APP_ENV` adalah `testing`, dan
`PERMISSION_GUARD_CHECK` menyalakan atau mematikannya.
`await PermissionRegistrar.current.checkGuard()` menjalankannya saat itu
juga, misalnya di `boot` sebuah service provider. Jangan menunggunya
(`await`) di dalam transaksi: di SQLite query-nya menunggu transaksi itu,
sehingga ia macet sampai busy timeout (default 5 detik) lalu menyerah
dengan `SQLITE_BUSY`, dicatat di level debug, tanpa warning.

## Gate dan middleware
<!-- sha256:c46a8f7ec6b1 -->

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
<!-- sha256:11e2d43563ce -->

Dengan `PERMISSION_WILDCARD=true` (`enable_wildcard_permission` dari
Spatie), permission dicocokkan per bagian:

| Diberikan | Mencakup |
| :-- | :-- |
| `posts.*` atau `posts` | `posts.edit`, `posts.edit.own` |
| `posts.edit,delete` | `posts.edit`, `posts.delete` |
| `posts.*.own` | `posts.edit.own`, bukan `posts.edit.all` |

## Cache
<!-- sha256:f5c49d289057 -->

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

Spatie menyimpan daftar role dan permission di cache Laravel selama 24 jam,
jadi Laravel bisa belum mengenal permission yang dibuat di sini, atau belum
tahu bahwa sebuah role kehilangan permission. Perubahan lewat Daravel menghapus
daftar itu bila keduanya memakai satu cache store (`database` atau `redis`)
dengan `CACHE_PREFIX` yang sama, dan Laravel memakai `permission.cache.key`
bawaan Spatie. Kalau tidak, jalankan
`php artisan permission:cache-reset` sesudahnya. Role dan permission yang
dimiliki sebuah model selalu dibaca dari database.

Mengosongkan cache tidak mengubah hal ini: versi bersama lalu mendapat
nilai baru, dan setiap server membaca ulang role dan permission. Selama
cache store tidak bisa dihubungi, pengecekan membaca database kira-kira
sekali per detik untuk setiap model, dan sebuah perubahan tetap tersimpan
tetapi melempar error dari store itu, karena server lain belum
mengetahuinya. Mereka mengetahuinya setelah store kembali dan sebuah role
atau permission dicek di server yang membuat perubahan. Setelah perintah
yang gagal dengan cara ini, jalankan `dartisan permission:cache-reset`.

Perubahan di dalam transaksi diberitahukan kepada yang lain setelah
transaksi itu commit, dan rollback tidak memberi tahu siapa pun. Bila
[tidak ada yang tahu apakah transaksi itu sudah commit](database.md#saat-tidak-ada-yang-tahu-apakah-sudah-di-commit),
mereka juga membaca ulang, seketika dan delapan kali lagi dalam empat menit
berikutnya, karena perubahannya bisa saja baru muncul saat itu. Pembacaan
ulang ini berhenti bila proses yang membuat perubahan berakhir.

## Teams
<!-- sha256:3481ca5c29a1 -->

Dengan `PERMISSION_TEAMS=true` (`permission.teams` di Spatie), role dan
pemberiannya menjadi milik team, untuk aplikasi tempat seorang user menjadi
admin di satu tenant dan agent di tenant lain. Secara default mati: tanpa
setelan itu tidak ada yang berlaku dari bagian ini, dan bentuk tabel tetap
sama.

Tetapkan team saat ini begitu tenant diketahui, di sebuah middleware
sebelum middleware `role:` dan `permission:`:

```dart
setPermissionsTeamId(tenant.id); // atau model team-nya; helper dari Laravel
await user.assignRole('agent'); // diberikan di team ini
await user.hasRole('agent'); // true hanya di team ini
getPermissionsTeamId(); // team saat ini
```

Team itu milik request, job, atau perintah yang menetapkannya, sehingga
request yang berjalan bersamaan tidak pernah melihat team satu sama lain;
job di queue menetapkan team-nya sendiri, seperti di Laravel. Request, job,
atau perintah yang tidak menetapkan team tidak punya team (tidak ada role
team), meski isolate-nya punya: team milik isolate, yang ditetapkan di luar
semua itu (misalnya di test), tidak pernah terlihat di dalamnya.
`Permission.setTeamId` dan `Permission.teamId` sama saja. Key team adalah
bilangan bulat 0 atau lebih, sesuai isi kolom team-nya: teks berisi angka
(`'12'`, dari route) dibaca sebagai bilangan, dan teks lain, atau key
negatif, melempar `ArgumentError` alih-alih sampai ke database, yang bisa
memotong `'7-west'` menjadi `7` (dan MySQL menulis `-1` sebagai `0`).
Hal yang sama berlaku untuk team yang diberikan sebagai `team:` ke
pengecekan, pencarian, atau `Role.create`, dan `--team` pada perintah
hanya menerima angka desimal (bukan `0x7` atau `+7`). Model team yang
belum disimpan tidak punya key dan juga melempar `ArgumentError`; hanya
`null` yang berarti tanpa team, atau team saat ini di `Role.create` dan
pencarian.

Team dengan key UUID (atau teks lain) belum didukung: kolom team bertipe
`unsignedBigInteger`, dan mengganti tipe kolom di migration saja tidak
cukup, karena setiap key team dibaca sebagai bilangan bulat sebelum sampai
ke query. Untuk sekarang, petakan setiap tenant ke key bilangan bulat (id
barisnya).

- `Role.create('agent')` membuat role milik team saat ini;
  `Role.create('admin', global: true)` membuat role global (team null),
  yang bisa diberikan di setiap team; `team:` menyebut team lain. Sebuah
  role hanya ditemukan (`findByName`, `findById`, nama yang diberikan ke
  `assignRole`) bila role itu global atau milik team saat ini, dan nama
  yang sudah dipakai salah satunya tidak bisa dibuat lagi di team itu,
  seperti di Spatie. Nama role global tidak boleh sudah dipakai role global
  lain; sebuah team boleh punya role sendiri dengan nama itu. Tabelnya
  tetap menjaga itu saat dua request membuat role yang sama bersamaan:
  `Role.create` yang kedua melempar `RoleAlreadyExists`, dan
  `findOrCreate` mengembalikan role yang dibuat request lain itu. Satu
  pengecualian: transaksi di MariaDB 11.6 ke atas
  (`innodb_snapshot_isolation`) tidak bisa membaca role yang di-commit
  setelah transaksi itu dimulai. Di sana `findOrCreate` melempar
  `RoleAlreadyExists`, jadi panggil sebelum transaksi.
- Bila team punya role sendiri dengan nama yang sama dengan role global,
  `findByName`, `findOrCreate`, dan nama yang diberikan ke `assignRole`
  mengambil role milik team; team lain mendapat role global. Spatie
  mengambil mana pun dari keduanya yang lebih dulu dikembalikan database.
- `assignRole`, `givePermissionTo`, beserta pencabutan dan sync-nya hanya
  mengubah pemberian di team saat ini, yaitu team yang berlaku saat
  dipanggil; tanpa team yang ditetapkan, semuanya melempar error, dan
  pengecekan tidak menemukan apa pun.
- `Role.findOrCreate` mencari dari, dan membuat di, team yang berlaku saat
  dipanggil. Tanpa team yang ditetapkan, method ini tidak melempar error: role
  global yang dicari atau dibuat, dan setiap team bisa memberikannya.
- Sebuah pengecekan (`hasRole`, `hasAllPermissions`, gate) melihat di team
  yang berlaku saat dipanggil, untuk semua yang dibacanya: team yang
  ditetapkan selagi berjalan tidak mengubahnya. Untuk gate, itu saat
  `Gate.allows` (atau `denies`, `inspect`, `authorize`, `any`) dipanggil,
  sebelum gate mencari user-nya. `team:` mengecek di team lain; model team
  yang diberikan di sana dibaca key-nya sekali, saat pengecekan dipanggil.
  Middleware `role:`, `permission:`, dan `role_or_permission:` memutuskan
  di team yang berlaku saat middleware itu dimasuki, baik untuk role user
  maupun gate; scope yang dibuka di dalam pengecekan gate (job yang
  dijalankan sebuah policy) membaca team-nya sendiri.
- `Role` (atau id) yang diberikan ke `hasRole` dan kerabatnya dicocokkan
  dari id-nya: `editor` milik team lain, atau `editor` global yang
  tertutup oleh role team bernama sama, bukan role yang dimiliki. Nama
  dicocokkan di antara role team saat ini dan role global.
- Isi sebuah role (`role_has_permissions`) sama di setiap team.
- Cache menyimpan role setiap model per team. Di dalam transaksi,
  pengecekan membaca database tanpa cache, dan perubahan diberitahukan ke
  isolate lain setelah transaksi di-commit: pemberian yang di-rollback
  tidak pernah tersimpan di cache.
- `permission:create-role`, `permission:assign`, dan `permission:revoke`
  menerima `--team=<key>`. `create-role --team` hanya mencari atau membuat
  role milik team itu sendiri, dan gagal tanpa mengubah apa pun bila
  namanya milik role global; `assign` dan `revoke` gagal tanpa team.
  `revoke` gagal, dengan pesan, bila role itu tidak diberikan: nama role
  team berarti role team itu, dan `--id` menyebut role dari id-nya (role
  global yang tertutup oleh role team).
  `permission:show` menyebut team setiap role team (`editor (team 2)`).

Tabelnya memerlukan kolom team, `team_id` kecuali
`PERMISSION_TEAM_FOREIGN_KEY` menyebut nama lain. `CreatePermissionTables`
membuatnya dalam bentuk teams dari Spatie selama teams aktif. Untuk tabel
yang dibuat tanpa teams, tambahkan `AddPermissionTeamFields` setelahnya,
migration `add_teams_fields` dari Spatie:

```dart
.withMigrations([
  ...migrations,
  const CreatePermissionTables(),
  const AddPermissionTeamFields(),
])
```

Tanpa migration itu, setiap `migrate` dengan teams aktif menyebut di stderr bahwa
kolomnya belum ada. Daftarkan hanya saat menyalakan teams: selama teams mati, migration itu
melempar error sebelum mengubah apa pun, sehingga tidak tercatat sudah
dijalankan dan tetap meng-upgrade tabel begitu teams menyala (milik Spatie
kembali tanpa pesan, lalu tidak pernah dijalankan lagi). Migration itu
hanya menambahkan unique index nama role global yang dijelaskan di bawah,
bila belum ada, saat tabelnya sudah dalam bentuk teams (dibuat begitu,
atau sudah di-upgrade oleh Laravel). Selain itu, role yang ada
menjadi global dan role serta permission yang sudah diberikan masuk ke
team `1`, seperti migration Spatie: pindahkan dengan `UPDATE` bila team
pertama Anda punya key lain. `model_has_roles` dan `model_has_permissions`
masing-masing disalin ke tabel baru, karena primary key tidak bisa diubah
di tempat pada semua database; kolom team-nya tetap ber-default `1`, seperti
yang diberikan migration Spatie, dan kolom lainnya tetap memakai tipe,
panjang, dan collation semula (di SQLite, milik tabel baru). Setiap langkah dilewati bila sudah
selesai, sehingga run yang berhenti di tengah (MySQL tidak bisa
membatalkan perubahan schema) diselesaikan oleh run berikutnya; unique
index lama di `roles` dicari dari kolomnya, apa pun namanya, dan pivot
baru yang tertinggal tanpa index atau foreign key-nya mendapatkannya.
Baris sebuah pivot disalin, dan tabel lamanya dikosongkan, dalam satu
transaksi, sehingga tabel baru tidak pernah di-drop. Bila tabel lama masih
berisi baris dan tabel baru sudah ditulisi (aplikasi berjalan di antara
dua langkah itu), migration berhenti tanpa mengubah apa pun: menggabungkan
keduanya bisa mengembalikan pemberian yang sudah dicabut. Pindahkan baris
yang harus tetap secara manual, kosongkan tabel lama, lalu jalankan lagi.
Kedua pivot diperiksa sebelum tabel mana pun diubah, sehingga penolakan
itu tidak datang setelah perubahan schema yang sudah di-commit MySQL.
Jangan biarkan aplikasi menulis role dan permission selama migration
berjalan, misalnya dengan maintenance mode: setiap pivot diperiksa lagi
tepat sebelum disalin, dan pemberian yang ditulis di antaranya menghentikan
migration di sana, dengan pesan yang menyebut apa yang tetap dan bahwa run
berikutnya melanjutkannya.
Baris yang role atau permission-nya sudah dihapus tidak disalin, dengan
peringatan yang menyebut jumlahnya. Di SQLite, unique constraint yang ditulis inline di
`CREATE TABLE roles` tidak bisa di-drop sebagai index, jadi tabelnya
dibangun ulang tanpa constraint itu. Migration ini berjalan dalam
transaksi hanya di PostgreSQL: MySQL dan MariaDB melakukan commit di
setiap perubahan schema, dan pembangunan ulang itu tidak bisa berjalan di
dalam transaksi. Rollback `AddPermissionTeamFields` membiarkan tabelnya apa
adanya, seperti milik migration Spatie: kolom team, index di bawah, dan semua
pemberian tetap ada, dan `migrate` berikutnya mendapati setiap langkah sudah
selesai. Yang mematikan team adalah `PERMISSION_TEAMS`: tanpa itu tidak ada
yang membaca team, sehingga role yang diberikan di satu team berlaku di mana
saja, dan role yang sama yang diberikan kepada satu model di dua team menjadi
satu. Rollback itu mencatat peringatan yang menghitung keduanya bila role atau
permission diberikan di lebih dari satu team (model yang tersimpan dengan dua
tipe, alias morph dan class-nya, dihitung sebagai dua di sana); cabut yang
tidak boleh berlaku sebelum Anda mematikan team. Yang diberikan sejak saat itu
tidak menyebut team. Di pivot yang di-upgrade `AddPermissionTeamFields`, ia
masuk ke team `1`, default kolom team-nya. Di pivot yang dibuat selagi team
menyala, oleh Laravel atau Daravel, kolom itu tidak punya default: PostgreSQL,
MySQL, dan MariaDB menolak barisnya, dan SQLite melewatkannya tanpa error. Beri
dulu kolom team di kedua pivot sebuah default.

Unique key Spatie di `roles` yang memuat kolom team meloloskan dua role
global bernama sama, karena SQL tidak menganggap dua null sama. Kedua
migration menambahkan unique index untuk nama role global beserta
guard-nya, `roles_global_role_names_unique`, yang juga berlaku bagi
aplikasi Laravel yang menulis ke tabel itu: partial index di PostgreSQL
dan SQLite, ekspresi di dalam index di MySQL mulai 8.0.13, dan di MariaDB,
serta MySQL sebelum 8.0.13, kolom generated `global_role` (1 untuk role
global) yang dicakup index itu. MariaDB menyembunyikannya dari
`SELECT *`; di MySQL lama itu, role memuatnya di antara atributnya, dan
`$role->replicate()` di Laravel ikut menyalinnya, yang ditolak server saat
insert: tulis `$role->replicate(['global_role'])` di sana (milik Daravel
melewatkannya sendiri untuk role yang punya kolom team). Kolom
`global_role` yang bukan kolom itu (milik aplikasi) ditolak sebelum ada
yang diubah, tidak pernah diberi index. Kolom team bernama `global_role`
(`PERMISSION_TEAM_FOREIGN_KEY`) ditolak di semua database, sebelum ada
tabel yang dibuat. Di SQLite, index bernama itu yang menyebut collation
sendiri (`name COLLATE BINARY`) dibuat ulang, sehingga membandingkan nama
seperti kolomnya, begitu pula index di MySQL dan MariaDB yang hanya memuat
awal nama (`name(50)`), yang menolak dua nama berawalan sama. Untuk
tabel team yang dibuat aplikasi Laravel, cantumkan juga
`AddPermissionTeamFields` agar index itu ditambahkan. Bila `roles` sudah
berisi role global yang sama dua kali, menurut cara database membandingkan
nama (dengan collation default MySQL, `Admin` dan `admin` sama), migration
berhenti sebelum
mengubah apa pun dan menyebut masing-masing beserta id-nya (20 nama pertama;
sisanya disebut jumlahnya): tidak ada yang
dihapus, karena masing-masing bisa sudah diberikan dan memberi
permission. Pindahkan pemberian (`model_has_roles`) dan grant
(`role_has_permissions`) ke role yang dipertahankan, hapus yang lain, lalu
jalankan lagi.

## Tabel buatan rilis sebelumnya
<!-- sha256:5890ca5cffe3 -->

Migrasi yang sudah tercatat tidak dijalankan lagi, jadi bagian tabel yang
terlewat oleh rilis sebelumnya tetap tidak ada. Periksa tabelnya sekali setelah
upgrade ke 1.37:

1. Jalankan `dartisan schema:diff`. Perintah ini menyebut tabel yang tidak ada,
   kolom dengan tipe lain, serta key, indeks, atau foreign key yang tidak ada
   atau berbeda.
2. Bandingkan yang tidak diperiksanya: collation `model_has_roles` dan
   `model_has_permissions`, dengan `SHOW CREATE TABLE` (MySQL, MariaDB) atau
   `\d` (PostgreSQL), dan bila memakai tim, apakah
   `roles_global_role_names_unique` mencakup nama utuh (bukan `name(50)`) dalam
   collation kolomnya.

Bila `permissions` ada tetapi salah satu tabel lain tidak ada, atau di MySQL dan
MariaDB sebuah foreign key tidak ada:

1. Catat `batch` pada baris `2026_10_27_000000_create_permission_tables` di
   `migrations`, lalu hapus baris itu.
2. Jalankan `dartisan migrate`. Migrasi menyebut yang kurang dan tidak mengubah
   apa pun. Tambahkan yang kurang, lalu jalankan lagi sampai tidak ada yang
   disebut: saat itulah barisnya dicatat kembali.
3. Segera kembalikan `batch` lama pada baris itu. Sebelum itu ia adalah batch
   terakhir, dan `dartisan migrate:rollback` berikutnya akan menghapus
   tabel-tabel ini beserta semua role dan permission di dalamnya.

Tiga keadaan ditangani dengan cara lain:

- `permissions` sendiri yang tidak ada: jangan lakukan langkah di atas, karena
  migrasi akan membuatnya lalu berhenti di tabel berikutnya yang sudah ada.
  Pulihkan tabel itu dari cadangan, dengan id yang disebut tabel lain.
- Foreign key di PostgreSQL: migrasi tidak memeriksanya di sana. Tambahkan
  sendiri yang kurang.
- `roles_global_role_names_unique` tidak ada atau hanya mencakup sebagian nama:
  hapus baris `2026_12_20_000000_add_teams_fields` dan jalankan
  `dartisan migrate` dengan `PERMISSION_TEAMS` menyala. Indeksnya dibuat, dan
  yang sudah selesai dilewati.

Kolom pivot yang diberi tipe atau collation bawaan oleh
`AddPermissionTeamFields` versi lama tidak diubah kembali: lakukan itu dengan
`ALTER TABLE`.

## Konfigurasi
<!-- sha256:7217751fc49d -->

| Variabel | Default | |
| :-- | :-- | :-- |
| `PERMISSION_GUARD` | `web` | `guard_name` role dan permission; kosong juga berarti `web` |
| `PERMISSION_GUARD_CHECK` | `true`, `false` bila `APP_ENV` adalah `testing` | Warning di [Berbagi role dengan aplikasi Laravel](#berbagi-role-dengan-aplikasi-laravel) |
| `PERMISSION_CACHE_TTL` | `5m` | Berapa lama perubahan dari aplikasi Laravel sampai terlihat |
| `PERMISSION_WILDCARD` | `false` | `enable_wildcard_permission` di Spatie |
| `PERMISSION_SUPER_ADMIN_ROLE` | tidak ada | Role yang lolos setiap pengecekan gate |
| `PERMISSION_DISPLAY_ROLE_IN_EXCEPTION` | `false` | `display_role_in_exception` di Spatie |
| `PERMISSION_DISPLAY_PERMISSION_IN_EXCEPTION` | `false` | `display_permission_in_exception` di Spatie |
| `PERMISSION_TEAMS` | `false` | Role dan pemberiannya menjadi milik team ([Teams](#teams)) |
| `PERMISSION_TEAM_FOREIGN_KEY` | `team_id` | Kolom team |

## Perintah
<!-- sha256:c2315f583fb1 -->

Tambahkan ke `bootstrap/commands.dart`, dari library tersendiri sehingga
server tidak ikut mengompilasi CLI:

```dart
import 'package:daravel_permission/commands.dart';

final List<CommandFactory> commands = [...permissionCommands];
```

| Perintah | Kegunaan |
| :-- | :-- |
| `permission:create-role <name> [--guard] [--permissions=a,b] [--team]` | Membuat role, dan memberinya permission |
| `permission:create-permission <name> [--guard]` | Membuat permission |
| `permission:assign <id> <role> [--model] [--guard] [--team] [--id]`, `permission:revoke ...` | Memberi atau mencabut role (`--model` adalah tipe yang disimpan, default `App\Models\User`) |
| `permission:show [--guard]` | Role terhadap permission |
| `permission:cache-reset` | Melupakan role dan permission yang di-cache |

## Bersama Laravel
<!-- sha256:c4bbf42a2bb0 -->

`bench/interop/permission.sh` menjalankan Laravel 12 dengan
spatie/laravel-permission 6 dan Daravel di satu database: Laravel
menjalankan migration dan memberi role, Daravel membacanya, Daravel memberi
role, lalu Laravel membacanya (`hasRole`, `can`), pada tabel tanpa teams.
Tabel teams memakai bentuk dan aturan Spatie (role diberikan di satu team,
role global dengan team null), sehingga aplikasi Laravel dengan
`'teams' => true` bisa berbagi tabel itu. Script tersebut tidak menjalankan
varian itu: `test/laravel_teams_rows_test.dart` di package ini memeriksanya
terhadap tabel dan baris yang ditulis source Spatie, dari kedua arah.
Model dengan [key berupa teks](#key-berupa-teks) juga tidak dijalankan di
sana.

## Padanan Laravel
<!-- sha256:929f62c732f7 -->

Bagian lain dari Laravel yang ikut didukung, beserta API yang bisa dicari di pub.dev.

| Laravel | Daravel | API | Catatan |
| :-- | :-- | :-- | :-- |
| `Route::middleware('role:admin\|editor')` | `.middleware(['role:admin\|editor'])` | `RoleMiddleware` | Juga `permission:` dan `role_or_permission:`, dengan pesan 403 dari Spatie. |
| `php artisan permission:show` | `dartisan permission:show` | `PermissionShowCommand` |  |
| `app(PermissionRegistrar::class)->forgetCachedPermissions()` | `await PermissionRegistrar.current.forgetCachedPermissions()` | `PermissionRegistrar.forgetCachedPermissions` |  |
