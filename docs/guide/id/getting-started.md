<!-- source: getting-started.md -->
<!-- sha256:00bf1c7bdb36 -->
# Memulai

> [!TIP]
> **Berikan panduan Daravel ke coding agent Anda.** Panduannya adalah server
> MCP di `https://mcp.daravel.dev/mcp`: gratis, tanpa akun, read-only, dalam
> bahasa Inggris dan Indonesia, panduan terbaru, dari branch main. Untuk menambahkannya
> ke Claude Code:
>
> ```bash
> claude mcp add --scope user --transport http daravel-docs https://mcp.daravel.dev/mcp
> ```
>
> Client lain menerima URL-nya sebagai server remote (Streamable HTTP);
> [mcp.daravel.dev](https://mcp.daravel.dev) menjelaskan sisanya. Di dalam
> proyek, [`dartisan mcp:serve`](dartisan.md#agen-ai-coding-mcp) adalah
> padanan lokalnya yang juga mengenal proyek itu sendiri.

## Kebutuhan
<!-- sha256:489bb339d8b0 -->

- Dart SDK `^3.14` (sudah termasuk di Flutter 3.50 atau lebih baru).
- Tidak ada yang lain untuk SQLite: `package:sqlite3` mengunduh build SQLite
  yang hash-nya diverifikasi saat build dan menyertakannya bersama aplikasi
  Anda. Untuk memakai library sistem operasi, tambahkan ke `pubspec.yaml`:

  ```yaml
  hooks:
    user_defines:
      sqlite3:
        source: system
  ```

## Membuat proyek
<!-- sha256:abc0e4d32166 -->

```bash
dart pub global activate dartisan_cli     # dari pub.dev
dartisan new blog                  # template api: auth, user, token, test
dartisan new tiny --template=minimal
cd blog
dartisan migrate --seed
dartisan serve --watch   # hot reload
```

Setiap proyek punya CLI miliknya sendiri, `bin/dartisan.dart`, yang mengenal
aplikasi Anda (`createApp()` di `bootstrap/app.dart`). Di dalam proyek,
`dartisan` global menjalankan CLI itu, sehingga `dartisan` saja menampilkan
semua command, termasuk milik Anda, dan `dartisan migrate --help`
menampilkan opsi sebuah command. `dart run bin/dartisan.dart <command>`
sama saja, tanpa tool global.

`dartisan` dari pub.dev menulis constraint `^<versi>` ke paket di pub.dev.
Bila dijalankan dari clone repositori Daravel (`dart run
packages/dartisan_cli/bin/dartisan.dart new`, `dart pub global activate
--source path`, atau executable yang dikompilasi di dalam clone), `dartisan
new` berhenti dan menyebutkan pilihannya, karena template sebuah clone bisa
memakai API yang belum ada di pub.dev:

```bash
dart run packages/dartisan_cli/bin/dartisan.dart new ../blog --path-deps
```

`--path-deps` menulis dependensi `path:` ke paket clone itu (`daravel`,
`daravel_mysql`, `dartisan_cli`, `daravel_test` dan `daravel_lints`),
`--path=<checkout>` ke clone lain, `--source=git` ke repositori git, dan
`--source=pub` tetap mengambil paket dari pub.dev. `dartisan` yang
diletakkan dependensi git di pub cache bukan clone, tetapi berhenti dengan
cara yang sama dan menyebutkan `--source=git --ref=<commit>` dengan
commit-nya sendiri; `--path-deps` ditolak di sana, karena `dart pub cache
clean` menghapus pub cache.

## Struktur proyek
<!-- sha256:e8f18d2cc211 -->

Tata letaknya mengikuti Laravel 12:

| Path | Kegunaan |
| :-- | :-- |
| `bootstrap/app.dart` | `createApp()`: routing, middleware, auth, rate limit, exception |
| `bootstrap/*.dart` | registry eksplisit: migrasi, seeder, job, policy, listener, command |
| `routes/api.dart`, `routes/web.dart`, `routes/console.dart` | route dan jadwal |
| `lib/app/http/controllers`, `requests`, `resources` | lapisan HTTP |
| `lib/app/models`, `jobs`, `events`, `listeners`, `policies` | domain |
| `database/migrations`, `seeders`, `factories` | skema dan data |
| `test/feature`, `test/unit`, `test/conformance` | test |
| `AGENTS.md` | Konvensi Daravel untuk coding agent AI ([dartisan](dartisan.md#agen-ai-coding-mcp)) |

Daravel tidak memakai reflection maupun code generation saat build. Apa yang
ditemukan Laravel secara otomatis dicantumkan secara eksplisit di
`bootstrap/`; generator `dartisan make:*` menambahkan entrinya untuk Anda,
dan `dartisan lint` melaporkan migrasi, seeder, job, command, dan model yang
belum masuk ke registry-nya. Policy dan listener tidak diperiksa.

## Generator
<!-- sha256:e50b1a585a76 -->

```bash
dartisan make:model Post --migration --factory
dartisan make:controller PostController --api --model=Post
dartisan make:request StorePostRequest
dartisan make:job PublishPost
```

Template-nya ada di `dartisan_cli`; `stub:publish` menyalinnya ke `stubs/`
agar bisa Anda ubah.

### Urutan untuk tabel baru
<!-- sha256:6786ab165f49 -->

Jalankan migrasi sebelum menulis kode yang membaca kolom barunya:

```bash
dartisan make:model Order --migration
# write the columns into the new file in database/migrations/
dartisan migrate
dartisan model:sync      # writes order.total, Order.cols.total, ... into the model
# then the controller, requests, resources and policy that use them
```

`dartisan migrate` mengompilasi seluruh aplikasi; `model:sync` tidak, tetapi
membutuhkan tabelnya. Jadi kode yang sudah menulis `order.total` menghentikan
migrasi yang justru membuat `total`. Bila itu terjadi, jadikan komentar route
dan entri di `bootstrap/` yang menuju kode itu, beserta import-nya, jalankan
kedua perintah tersebut, lalu kembalikan baris-baris itu.

## String atau bertipe
<!-- sha256:daede45ecabc -->

Daravel menerima string yang Anda kenal dari Laravel: alias middleware, nama
kolom dan relasi, string aturan validasi. Sebagian besar juga punya bentuk
bertipe, yang disediakan Daravel (`Mw`, rantai `Rules`, singkatan durasi) atau
yang ditulis `dartisan model:sync` ke setiap model (`cols` dan `rels`). Kedua
bentuk adalah Daravel, dan tidak ada yang deprecated. Saat berjalan, bentuk
bertipe adalah string yang diwakilinya, jadi SQL, middleware, dan error
validasinya sama, dan keduanya bisa dicampur dalam satu list atau satu query.
Yang ditambahkan bentuk bertipe: compiler memeriksanya, editor menampilkan apa
yang cocok setelah `Mw.`, `Post.cols.`, atau `Rules.required().`, dan saat
sebuah kolom atau relasi diganti namanya, `model:sync` menulis token yang baru,
sehingga setiap tempat yang masih memakai yang lama berhenti dikompilasi,
bukannya gagal saat berjalan.

Karena itu kami menyarankan bentuk bertipe untuk aturan validasi dan kolom,
dan proyek baru memintanya: `analysis_options.yaml`-nya menyalakan
`string_validation_rule` dan `string_column_name`, sehingga `dartisan lint`
dan `test/architecture_test.dart` melaporkan string seperti
`Post.where('views', '>=', 10)` atau `Post.query().orderByDesc('id')`,
meskipun string itu berfungsi. `dartisan lint --fix` menulis ulang string
semacam itu. Kalau Anda lebih suka string ala Laravel, ubah kedua aturan itu
menjadi `false`; biarkan `prefer_sql_identifier` menyala, karena aturan itu
soal keamanan, bukan gaya.

<!-- strings-and-typed-table -->

| Tugas | String | Bertipe |
| :-- | :-- | :-- |
| Middleware | `['auth', 'throttle:60,1']` | `[Mw.auth(), Mw.throttleLimit(maxAttempts: 60)]` |
| Kondisi | `.where('published', true)` | `.where(Post.cols.published.eq(true))` |
| Urutan | `.orderByDesc('id')` | `.orderByDesc(Post.cols.id)` |
| Eager loading | `.with_(['posts.comments'])`, `.withCount('posts')` | `.with_([User.rels.posts.comments])`, `.withCount(User.rels.posts)` |
| Validasi | `'required\|email\|max:255'` | `Rules.required().email().max(255)` |
| Durasi | `const Duration(minutes: 10)` | `10.minutes` |

Selengkapnya: [middleware](routing.md#middleware), [query](database.md#query),
[jalur relasi bertipe](orm.md#jalur-relasi-bertipe),
[validasi](validation.md), dan [waktu](helpers.md#waktu).

Setiap pasangan di bawah ini dijalankan di
`packages/daravel/test/docs/strings_and_typed_test.dart`, yang memeriksa bahwa
kedua bentuk mengirim SQL yang sama dengan binding yang sama, menjawab dengan
status dan error validasi yang sama, dan menyimpan nilai selama waktu yang
sama. Middleware, sebagai alias dan sebagai token `Mw`:

<!-- include: packages/daravel/test/docs/strings_and_typed_test.dart#strings-middleware -->
```dart
router.get('/feed', feed).middleware(['auth', 'throttle:60,1']);
```
<!-- /include -->

<!-- include: packages/daravel/test/docs/strings_and_typed_test.dart#typed-middleware -->
```dart
router.get('/feed', feed).middleware([
  Mw.auth(),
  Mw.throttleLimit(maxAttempts: 60),
]);
```
<!-- /include -->

Query, dengan nama kolom dan dengan `Post.cols`:

<!-- include: packages/daravel/test/docs/strings_and_typed_test.dart#strings-query -->
```dart
final posts = await Post.query()
    .where('published', true)
    .orderByDesc('id')
    .get();
```
<!-- /include -->

<!-- include: packages/daravel/test/docs/strings_and_typed_test.dart#typed-query -->
```dart
final posts = await Post.query()
    .where(Post.cols.published.eq(true))
    .orderByDesc(Post.cols.id)
    .get();
```
<!-- /include -->

Eager loading, dengan nama relasi dan dengan `User.rels`:

<!-- include: packages/daravel/test/docs/strings_and_typed_test.dart#strings-eager -->
```dart
final users = await User.query()
    .with_(['posts.comments'])
    .withCount('posts')
    .get();
```
<!-- /include -->

<!-- include: packages/daravel/test/docs/strings_and_typed_test.dart#typed-eager -->
```dart
final users = await User.query()
    .with_([User.rels.posts.comments])
    .withCount(User.rels.posts)
    .get();
```
<!-- /include -->

Validasi, dengan string aturan dan dengan rantai `Rules`:

<!-- include: packages/daravel/test/docs/strings_and_typed_test.dart#strings-validation -->
```dart
final data = await request.validate({
  'name': 'required|string|max:255',
  'email': 'required|email|max:255',
});
```
<!-- /include -->

<!-- include: packages/daravel/test/docs/strings_and_typed_test.dart#typed-validation -->
```dart
final data = await request.validate({
  'name': Rules.required().string().max(255),
  'email': Rules.required().email().max(255),
});
```
<!-- /include -->

Durasi, sebagai `Duration` dan dengan singkatannya, yang bukan konstanta (di
tempat Dart membutuhkan konstanta, tulis `const Duration(...)`):

<!-- include: packages/daravel/test/docs/strings_and_typed_test.dart#strings-duration -->
```dart
final stats = await Cache.remember(
  'stats',
  const Duration(minutes: 10),
  Stats.compute,
);
```
<!-- /include -->

<!-- include: packages/daravel/test/docs/strings_and_typed_test.dart#typed-duration -->
```dart
final stats = await Cache.remember(
  'stats',
  10.minutes,
  Stats.compute,
);
```
<!-- /include -->

Beberapa API untuk sekarang hanya menerima string:

- **Pada model:** nama relasi untuk `relatedQuery`, `related`,
  `relationLoaded`, `loadMissing`, `attach`, `detach`, `sync`,
  `syncWithoutDetaching`, `toggle`, dan `updateExistingPivot`, serta kolom
  untuk `increment` dan `decrement` (`name` sebuah token adalah string-nya:
  `post.increment(Post.cols.views.name)`).
- **Pada query model:** kolom untuk `whereIn`, `whereNotIn`, `whereNull`,
  `whereNotNull`, `whereBetween`, `whereNotBetween`, `whereColumn`,
  `whereLike`, `whereNotLike`, `whereDate`/`whereYear`/`whereMonth`/`whereDay`,
  `whereJsonContains`, dan `whereJsonLength`, kolom-kolom untuk `whereAny`,
  `whereAll`, dan `whereNone`, serta kolom bentuk `or…` dari semuanya.
  Untuk enam yang pertama, berikan kondisi bertipe ke `where` (atau
  `orWhere`) sebagai gantinya: `inValues`, `notInValues`, `isNull()`,
  `isNotNull()`, `between`, dan `notBetween`. Kolom untuk `selectVector`,
  `orderByVectorDistance`, dan `whereVectorSimilarTo` juga berupa string.
- **Query `DB.table(...)`** tidak punya model, jadi tidak punya `cols`:
  kolomnya berupa string, seperti di Laravel.
- **Middleware yang didaftarkan paket** (`role`, `permission`, `session`,
  `csrf`, `teobiefy`, ...) belum punya token `Mw`.
- **`request.validate`** menerima nama field sebagai string; form request
  menamai field-nya dengan konstanta `Field<T>`
  ([Input bertipe](validation.md#input-bertipe)).

## Memeriksa aplikasi
<!-- sha256:83a36911e9d7 -->

```bash
dartisan db:show                      # tabel beserta jumlah kolom dan baris
dartisan db:table users --limit=5     # kolom, lalu baris-baris pertama
dartisan tinker "await User.query().where('email', 'test@example.com').count()"
```

`tinker` mengevaluasi satu ekspresi Dart di dalam aplikasi yang sudah di-boot
(model sudah di-import untuk Anda) dan mencetak hasilnya; model dan koleksi
dicetak sebagai JSON. Dart tidak punya `eval`, jadi setiap pemanggilan
mengompilasi program kecil dan mem-boot aplikasi lagi; sekali jalan, bukan
REPL.

## Build dan menjalankan
<!-- sha256:49313cd3d879 -->

```bash
dartisan build           # dart build cli → build/server/bundle
APP_ISOLATES=4 ./build/server/bundle/bin/server
dartisan build --docker  # Dockerfile multi-stage
```

Bundle-nya berupa direktori: `bin/server` ditambah `lib/` berisi SQLite yang
disertakan dan, bila di-build di Linux, aplikasi yang sudah dikompilasi
(`libdartaotserver.so`, yang dijalankan `bin/server`). Deploy seluruh
direktorinya. Lihat [Deployment](deployment.md).
