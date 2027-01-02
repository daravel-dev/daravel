<!-- source: testing.md -->
<!-- sha256:7401f8d505b6 -->
# Testing

`package:daravel_test` menjalankan aplikasi Anda tanpa membuka socket:

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#testing -->
```dart
(await client.get('/api/posts'))
    .assertOk()
    .assertJsonPath('data.0.title', 'Hello')
    .assertJsonPath('meta.total', 1);

(await client.post(
  '/api/posts',
  json: {'title': 'x'},
)).assertUnauthorized().assertJsonPath('message', 'Unauthenticated.');

(await client.get('/api/posts/99')).assertNotFound();
```
<!-- /include -->

- `TestClient(app)` dengan `actingAs(user)`, `withToken(token)`, `browser()`,
  `withSession`, `withCookie`, `followingRedirects()`,
  `withHeaders`, `withoutExceptionHandling()`.
- Assertion `TestResponse`: helper status, `assertJson`,
  `assertExactJson`, `assertJsonPath`, `assertJsonPathExists`,
  `assertJsonMissingPath`, `assertJsonStructure`,
  `assertJsonValidationErrors`, header, cookie, `assertRedirect`, session
  (`assertSessionHas`, `assertSessionHasErrors`), dan guard
  (`assertAuthenticated`, `assertGuest`).
- `refreshDatabase(() => createApp(env: testEnv()))` menjalankan setiap
  `db.test` di dalam transaksi yang di-rollback (`RefreshDatabase` dari
  Laravel); `assertDatabaseHas` / `assertDatabaseMissing` /
  `assertDatabaseCount`. `DB.inTransaction` dan
  `DB.transactionLevel()` menghitung transaksi itu, seperti di Laravel;
  `DB.inApplicationTransaction` dan `DB.applicationTransactionLevel()`
  tidak ([Database](database.md#query)). Test yang mengakhiri transaksi itu dengan
  SQL-nya sendiri (`COMMIT`, juga di dalam skrip; di MySQL dan MariaDB juga
  `CREATE TABLE`) gagal dengan `StateError`, sebab barisnya akan tertinggal.
- Fake: `Event.fake()`, `Queue.fake()`, `Storage.fake()`, dengan
  `assertDispatched`, `assertPushed`, ... `refreshDatabase` melepas fake
  `Event` dan `Queue` setelah setiap test, juga fake `Mail`,
  `Notifications`, `Broadcast`, `Storage`, dan `Http` (sejak 1.38.0) yang
  dipasang oleh test atau `setUp`; yang dipasang di `setUpAll` tetap ada.
  Tanpa `refreshDatabase`, `Http.fake()` tetap terpasang sampai
  `Http.factory.restore()`.
- Gangguan: `Storm` membuat Redis, database, atau upstream gagal selama satu
  test ([di bawah](#saat-ada-yang-gagal)).
- Waktu: `freezeTime()`, `travel(duration)`, `travelTo(time)`; waktu domain
  membaca `Clock.now()`.
- Command: `db.dartisan(commands, ['stock:report'])` menjalankan sebuah
  command `dartisan` di aplikasi milik test dan memeriksa output serta
  exit code-nya (`$this->artisan()` di Laravel, [di bawah](#command-dartisan)).
- Arsitektur: `expectRegistryComplete()` dan lint lewat `dartisan lint`.
- Form request: `expectFormRequestTyped(form, sampleInput, read: (input)
  => input.typed)` memvalidasi sebuah contoh input lalu membaca setiap
  field sebagai tipe yang dideklarasikan, sehingga `Field<int>` yang
  rule-nya meloloskan string gagal di sini, bukan sebagai 500 di produksi
  ([Validasi](validation.md#input-bertipe)). `make:request` menulis satu
  test seperti itu.

Jalankan suite-nya dengan `dartisan test` (`--coverage` menulis
`coverage/`), atau bersama semua yang harus dilewati sebuah perubahan,
termasuk format dan analisis, lewat
[`dartisan check`](dartisan.md#memeriksa-perubahan).

### Aplikasi untuk test
<!-- sha256:83582e0ed7da -->

`bootTestApp(createApp)` membuat aplikasi dengan environment test lalu
mem-boot-nya. `createApp` adalah fungsi di `bootstrap/app.dart`, bertipe
`TestAppFactory`. Environment-nya `testEnv()`:

- `APP_ENV=testing`
- `DB_CONNECTION=sqlite` dan `DB_DATABASE=:memory:`, database baru di
  memori untuk setiap aplikasi
- `DB_URL=` (kosong, jadi diabaikan): `DB_URL` di `.env` tidak sampai ke
  test
- `SESSION_DRIVER=array` (sejak 1.29), session di memori seperti
  `phpunit.xml` Laravel, sehingga test route web tidak membutuhkan tabel
  `sessions`; berikan `{'SESSION_DRIVER': 'database'}` untuk menguji tabel
  itu sendiri

Base path-nya direktori saat ini, yang oleh `dart test` diatur ke root
package. Sebelum:

```dart
setUp(() async {
  app = createApp(
    basePath: Directory.current.path,
    env: {
      'APP_ENV': 'testing',
      'APP_NAME': 'Starter',
      'DB_CONNECTION': 'sqlite',
      'DB_URL': 'sqlite::memory:',
    },
  );
  await app.boot();
  client = TestClient(app);
});
tearDown(() => app.shutdown());
```

Sesudah:

```dart
setUp(() async {
  app = await bootTestApp(createApp, env: {'APP_NAME': 'Starter'});
  client = TestClient(app);
});
tearDown(() => app.shutdown());
```

Nilai `env` diterapkan sesudah environment test, sehingga bisa
menggantinya. Mematikan aplikasi tetap menjadi langkah test, di dekat
tempat ia dijalankan. `tearDown(() => app.shutdown())` tetap berupa
closure: `app` baru diisi di `setUp`, dan tear-off `app.shutdown` akan
membacanya saat `tearDown` dipanggil, sebelum `setUp` berjalan. Dengan
`refreshDatabase`, berikan `testEnv()` sendiri: `refreshDatabase(() =>
createApp(basePath: Directory.current.path, env: testEnv()))`.

Sejak 1.29 pengaturan database ini sama dengan `phpunit.xml` Laravel, dan
override database memilih koneksi seperti di `.env` (hingga 1.28,
`DB_URL=sqlite::memory:` mengubah setiap koneksi bawaan, juga yang
bernama `mysql`, menjadi SQLite di memori):

| `env` | Test berjalan di |
|---|---|
| tanpa override database | SQLite di memori |
| `{'DB_DATABASE': 'database/testing.sqlite'}` | file SQLite itu |
| `{'DB_CONNECTION': 'mysql', 'DB_HOST': 'db.test', 'DB_DATABASE': 'app_test'}` | database MySQL itu (`pgsql`, `mariadb` sama) |
| `{'DB_CONNECTION': 'mysql'}` saja | tidak ada: nama database-nya tetap `:memory:`, dan membuka koneksinya melempar `ConfigException` sebelum mencapai server yang disebut `.env` |
| `{'DB_URL': '...'}` | URL itu, diterapkan ke setiap koneksi bawaan seperti di `.env`; `{'DB_URL': 'sqlite::memory:'}` adalah perilaku 1.28 |

Nilai `DB_*` lain yang dibaca koneksi server (`DB_PORT`, `DB_USERNAME`,
`DB_PASSWORD`) diambil dari `.env`, `.env.testing` atau environment proses
kecuali `env` memberikannya.

### Fake
<!-- sha256:d521030ca86a -->

Laravel memanggil assertion pada facade (`Queue::assertPushed`). Di sini
`Queue.fake()` mengembalikan fake-nya, dan assertion adalah method dari objek
yang dikembalikan itu; tidak ada `Queue.assertPushed`:

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#queue-fake -->
```dart
final jobs = Queue.fake();
await Queue.dispatch(const PublishPost(1)).onQueue('posts');
jobs.assertPushed<PublishPost>((job) => job.postId == 1);
```
<!-- /include -->

`Event.fake()`, `Mail.fake()`, dan `Notifications.fake()` bekerja dengan cara
yang sama. Semuanya berlaku untuk aplikasi pada scope saat ini, jadi panggil
di dalam `app.run(...)` atau `db.test`. Untuk request dari `TestClient`:
`final jobs = await app.run(() async => Queue.fake());`, lalu request-nya,
lalu `jobs.assertPushed<PublishPost>()`.

## Path JSON
<!-- sha256:ab477e4f6d48 -->

`assertJsonPath`, `assertJsonPathExists`, `assertJsonMissingPath`,
`assertJsonCount`, dan `assertJsonStructure` menerima path dengan notasi
titik: setiap segmen adalah key sebuah object atau indeks sebuah list
(`data.items.0.id`). `assertJsonStructure` dengan path gagal ketika tidak ada
apa pun di sana, juga untuk struktur kosong.

Seperti di Laravel, `assertJsonPath(path, null)` juga lolos ketika tidak
ada apa pun di path itu, sehingga tidak menyadari field yang berhenti
dikirim API. Untuk memastikan field-nya ada, tambahkan
`assertJsonPathExists`, yang lolos untuk `null` yang ada dan gagal untuk
field yang hilang; `assertJsonMissingPath` adalah kebalikannya:

<!-- include: packages/daravel_test/test/json_path_test.dart#json-paths -->
```dart
response
    .assertJsonPathExists('data.deleted_at') // present, even when null
    .assertJsonPath('data.deleted_at', null)
    .assertJsonMissingPath('data.password'); // absent
```
<!-- /include -->

Ketika sebuah path tidak menuju ke mana pun, pesan kegagalannya menyebut
segmennya dan apa yang ada di sana: `key [deleted_at] is missing at [data]
(keys there: id, title)`, `index [2] is out of range at [data.tags] (list
length 2)`, `[first] is not a list index at [items] (list length 2)`, atau
`[name] cannot be read at [data.author]: it is null, not an object or a
list`. Paling banyak 20 key yang disebut.

## Route web: cookie, session, dan CSRF
<!-- sha256:eec409e198da -->

Test di Laravel menyimpan session di memori antar-request dan melewati
CSRF. Daravel membaca session dari cookie-nya di setiap request dan tetap
memeriksa CSRF di dalam test, jadi test untuk route `web` berperilaku seperti
browser: `client.browser()` menyimpan cookie yang di-set aplikasi di sebuah
`CookieJar` dan mengirimkannya kembali, meminta HTML, dan mengirim cookie
`XSRF-TOKEN` kembali sebagai header `X-XSRF-TOKEN` pada `POST`, `PUT`,
`PATCH`, dan `DELETE`, seperti yang dilakukan Axios, sehingga
`VerifyCsrfToken` menerima request tersebut:

```dart
final browser = TestClient(app).browser();

(await browser.get('/login')).assertOk().assertCookie('XSRF-TOKEN');

(await browser.post('/login', form: {'email': 'ana@x.io', 'password': 'wrong'}))
    .assertRedirect('/login')
    .assertSessionHasErrors(['email'])
    .assertSessionHasInput('email', 'ana@x.io')
    .assertGuest(guard: 'web');

(await browser.post('/login', form: {'email': 'ana@x.io', 'password': 'secret'}))
    .assertRedirect('/dashboard')
    .assertAuthenticatedAs(ana, guard: 'web');

(await browser.followingRedirects().post('/logout')).assertOk().assertGuest();
```

- `browser(xsrf: false)` tidak menambahkan header, untuk menguji `419`
  karena token tidak ada; form yang mengirim field `_token` tetap lolos.
- `followingRedirects()` mengikuti redirect dengan `GET` dan mengembalikan
  respons terakhir, dengan cookie dari setiap langkah tetap disimpan.
- `withSession({'cart': [...]})` memasukkan data ke session yang dimulai
  group `web`. Client browser mengisinya hanya pada request berikutnya, lalu
  session tersebut bertahan lewat cookie (`withSession` berikutnya menambah
  isinya); client lain mengisinya di setiap request.
- `withCookie(name, value)` / `withCookies` mengirim cookie yang dienkripsi
  seperti yang diharapkan `EncryptCookies` (`CookieValuePrefix` dari Laravel
  dengan key aplikasi); `withUnencryptedCookie` / `withUnencryptedCookies`
  mengirimnya apa adanya.
- Pada respons: `assertSessionHas(key, [value])` (sebuah nilai, `Matcher`,
  atau `bool Function(Object?)`), `assertSessionHasAll`,
  `assertSessionMissing`, `assertSessionHasInput`, `assertSessionHasErrors`
  (satu field, list, atau map dari field ke pesan),
  `assertSessionDoesntHaveErrors`, `assertSessionHasNoErrors`;
  `assertCookie`, `assertPlainCookie`, `assertCookieExpired`,
  `assertCookieNotExpired`, `assertCookieMissing`; `assertRedirect('/path')`
  (path dan URL absolut dari halaman yang sama dianggap cocok) dan
  `assertRedirectContains`.
- `assertAuthenticated(guard:)`, `assertGuest(guard:)`, dan
  `assertAuthenticatedAs(user, guard:)` membaca user yang dimiliki setiap
  guard saat request selesai. Guard di Laravel bertahan melewati request;
  di sini guard yang tidak ditanya selama request (tanpa middleware `auth`,
  tanpa `Auth.user()`, tanpa login) dihitung sebagai guest, dan
  `assertAuthenticated` menyebutkannya: lakukan assertion pada respons
  login atau pada halaman di balik `auth`.

Assertion session membutuhkan group `web` dari `daravel_session` pada
route tersebut; `daravel_test` membaca session lewat interface core
`SessionStore` dan tidak bergantung pada package itu. Semua ini juga
bekerja lewat transport socket.

## Command dartisan
<!-- sha256:6b484aaa7f57 -->

`dartisan(app, commands, args)` menjalankan sebuah command `dartisan` di
aplikasi milik test, di isolate ini (padanan `$this->artisan()` di
Laravel), lalu mengembalikan exit code-nya dan apa yang ditulisnya. Pada
`refreshDatabase`, `db.dartisan(commands, args)` menjalankannya di dalam
transaksi test, sehingga command melihat baris yang dimasukkan test,
`Queue.fake()`, dan `freezeTime()`:

```dart
import '../bootstrap/commands.dart';

final db = refreshDatabase(
  () => createApp(basePath: Directory.current.path, env: testEnv()),
);

void main() {
  db.test('stock:report names the next action', () async {
    await Product.query().create({'name': 'Tea', 'stock': 0});
    (await db.dartisan(commands, ['stock:report', '--next']))
        .assertSuccessful()
        .expectsOutput('Next: reserve Tea')
        .doesntExpectErrorOutput();
  });

  db.test('data:purge refuses without --force', () async {
    (await db.dartisan(commands, ['data:purge']))
        .assertExitCode(1)
        .expectsErrorOutputToContain('--force');
  });
}
```

- `commands` adalah daftar dari `bootstrap/commands.dart`; command bawaan
  bisa ditambahkan ke dalamnya (`[...commands, MigrateCommand.new]`).
  Setiap command diberi factory yang mengembalikan aplikasi milik test,
  yang sudah di-boot: `withApp` dari `DaravelCommand` memakai aplikasi yang
  sudah di-boot dan membiarkannya tetap berjalan (sejak 1.30), begitu pula
  `doctor`, `down`, dan `up` (`(createApp) => UpCommand(createApp:
  createApp)`). `dartisan(app, ...)` mem-boot `app` bila belum, dan tidak
  pernah mematikannya.
- Command berjalan di dalam `app.run`. Apa yang ditulisnya ke `stdout`, ke
  `stderr`, dan lewat `print` ditangkap; warna tidak ikut dibandingkan,
  begitu pula spasi di akhir baris. Hanya yang berjalan di isolate dan
  zone milik test yang ditangkap: bukan output isolate lain atau proses
  anak yang dijalankan dengan `inheritStdio`, dan `exit()` mengakhiri
  seluruh test. Command yang berjalan sampai dihentikan, seperti
  `queue:work` atau `serve`, tidak diuji dengan cara ini: uji job atau
  route-nya saja.
- Exit code dan stderr sama dengan `dartisan`: usage error (opsi atau
  command yang tidak ada) menjadi exit code 64 dengan usage-nya; error
  framework (`DaravelException`), query yang gagal (`QueryException`),
  `StateError`, `ArgumentError`, atau `TimeoutException` menjadi exit code 1
  dengan `Error: ` dan pesannya
  (beserta stack trace dengan `--verbose` atau `DARAVEL_DEBUG=true`).
  Exception lain yang dilempar command menggagalkan test dengan stack
  trace-nya.
- Pada hasilnya: `assertExitCode(code)`, `assertSuccessful()`,
  `assertFailed()`; `expectsOutput(line)` (satu baris utuh),
  `doesntExpectOutput([line])` (tanpa baris: tidak ada output sama
  sekali), `expectsOutputToContain(text)`,
  `doesntExpectOutputToContain(text)`; `expectsErrorOutput(line)`,
  `expectsErrorOutputToContain(text)`, `doesntExpectErrorOutput([line])`
  untuk stderr; `expectsTable(headers, rows)`, satu baris header lalu
  setiap baris data, dengan sel yang dipisahkan spasi (seperti yang ditulis
  `Console.table`) atau garis (`| a | b |`). `exitCode`, `output`, dan
  `errorOutput` tersedia untuk hal lainnya. Expectation yang gagal menyebut
  command-nya dan menampilkan kedua output.

Jawaban untuk pertanyaan command diberikan sebelum command berjalan,
sesuai urutan pertanyaannya:

```dart
(await db
        .dartisan(commands, ['user:create'])
        .expectsQuestion('What is the name?', 'Ana')
        .expectsQuestion('Password?', 'secret')
        .expectsChoice('Which role?', 'admin', ['admin', 'editor'])
        .expectsConfirmation('Create Ana?', answer: true))
    .assertSuccessful()
    .expectsOutput('Created Ana.');
```

Pertanyaan dibaca dari stdin, seperti `ask`, `secret`, `confirm`, dan
`choice` dari `DaravelCommand` membacanya
([dartisan](dartisan.md#command-buatan-sendiri)), begitu pula
`stdin.readLineSync()` milik command sendiri; bagi command, stdin adalah
sebuah terminal. Pertanyaan yang diajukan adalah prompt yang sedang
ditunggu command: baris terakhirnya, atau baris di atas prompt tanpa kata
(`> `). Seperti di Laravel, baris itu harus berisi pertanyaan secara utuh:
`expectsQuestion('Name?', ...)` tidak cocok dengan `Last Name?`. Warna,
spasi di kedua ujung, dan apa yang ditambahkan `ConsolePrompts` (default
seperti ` [Ana]`, ` (yes/no) [no]` setelah sebuah konfirmasi) tidak
dihitung. Opsi sebuah choice adalah baris tersendiri di dekat prompt itu
(opsi yang diharapkan, atau baris dengan penanda daftar seperti
`[1] admin`, `a)`, atau `-`: hanya angka atau satu huruf yang menomori
opsi), dan pertanyaannya boleh berada di atasnya; kata yang sama di baris
sebelumnya tidak dihitung. `confirm` atau `choice` yang bertanya lagi
setelah jawaban lain diharapkan lagi (`expectsChoice` sekali untuk setiap
kali ia bertanya). Membaca stdin sebagai stream atau per
byte menggagalkan test: hanya `readLineSync()` yang mendapat jawabannya.
Pertanyaan yang tidak diharapkan, atau
pertanyaan lain, menggagalkan test di tempat pertanyaan itu diajukan,
meskipun command menangkap kegagalannya; pertanyaan yang diharapkan tetapi
tidak pernah diajukan menggagalkannya setelah command selesai. Jawaban
muncul di `output` seperti terminal meng-echo-nya, kecuali jawaban secret.
`expectsChoice` juga memeriksa bahwa setiap opsi yang diberikan memang
ditawarkan sebagai baris tersendiri; `expectsConfirmation` menjawab `yes`
atau `no` (default `answer: false`).

## Di dalam proses atau lewat socket
<!-- sha256:7ad26dcea09c -->

`TestClient` memanggil `Application.handle` secara langsung: cepat, dan
cukup untuk sebagian besar test. Apa yang dilakukan `dart:io` sendiri
terhadap respons (header default, `HEAD`, `Content-Length`, kompresi) hanya
terlihat di socket sungguhan, jadi test yang sama bisa dijalankan melalui
`ServerEngine` sungguhan di port loopback:

```bash
DARAVEL_TEST_TRANSPORT=socket dart test      # setiap TestClient di suite
```

```dart
final client = TestClient(app, transport: .socket); // satu client
```

Aplikasi melihat request yang sama dengan cara mana pun (host `localhost`,
byte JSON, form, dan multipart yang sama), `actingAs`, `withSession`, serta
assertion session dan guard tetap bekerja, redirect hanya diikuti dengan
`followingRedirects()`, dan body gzip tidak dibuka. `terminate()` milik
middleware dan callback `request.defer` sudah berjalan saat panggilan
kembali, dan error yang tidak di-`await` siapa pun menggagalkan panggilan itu
bila muncul sebelum itu. Dua hal tetap di dalam proses:
`withoutExceptionHandling()` (exception tidak bisa menyeberangi socket) dan
header yang tidak bisa dikirim `HttpClient` (nilai non-ASCII, seperti pada
fuzzing). Di bawah `refreshDatabase`, server berjalan di dalam transaksi
milik test. Menjalankan suite dengan kedua cara di CI menangkap apa yang
tidak terlihat oleh test di dalam proses.

## Saat ada yang gagal
<!-- sha256:60cd8a1a7bc5 -->

Apa jawaban aplikasi saat Redis, database, atau penyedia pembayarannya mati,
dan apakah aplikasi pulih tanpa di-restart? `Storm` membuat semuanya gagal di
dalam test biasa, tanpa Docker, dan mengembalikannya saat test selesai:

<!-- include: packages/daravel_redis/test/storm/guide_examples_test.dart#storm-redis -->
```dart
test('the shop goes on without its cache', () async {
  final redis = await TestRedis.start();
  final app = await bootTestApp(
    createApp,
    env: {'CACHE_STORE': 'redis', 'REDIS_URL': redis.url},
  );
  addTearDown(app.shutdown);
  final client = TestClient(app);

  final storm = await Storm.redisDown(redis);
  (await client.get('/products')).assertOk();

  await storm.end(); // Redis is back, and nobody restarted
  (await client.get('/products')).assertOk();
});
```
<!-- /include -->

`TestRedis` adalah Redis kecil di dalam proses test, untuk cache beserta
lock-nya, session, denylist JWT, dan `throttle`. Perintah lain (queue di
Redis, `Cache.tags`) dijawab dengan error yang menyebut nama perintahnya:
uji fitur itu di server sungguhan. `Storm.redisDown(redis, outage:
RedisOutage.silent)` menerima koneksi tetapi tidak pernah menjawab, seperti
server yang macet; perintah yang sudah dikirim baru dijalankan saat server
kembali. `RedisOutage.dropped` langsung memutus koneksi. Pakai
`REDIS_COMMAND_TIMEOUT` yang pendek untuk Redis yang diam.

<!-- include: packages/daravel_redis/test/storm/guide_examples_test.dart#storm-others -->
```dart
final upstream = await Storm.hungUpstream(app, 'api.pay.test/*');
(await client.post('/checkout')).assertStatus(503);
expect(upstream.hits, 1);

Storm.slowDatabase(app, 200.milliseconds);
(await client.get('/orders')).assertOk();

Storm.exhaustedPool(app);
(await client.get('/orders')).assertStatus(503);
```
<!-- /include -->

- `Storm.slowDatabase(app, delay)` menambahkan jeda pada setiap statement dan
  pada awal setiap transaksi.
- `Storm.exhaustedPool(app)` membuat tidak ada statement atau transaksi yang
  mendapat koneksi, juga di SQLite dalam memori. Transaksi yang sudah dimulai
  aplikasi tetap berjalan; transaksi milik `refreshDatabase` tidak dihitung.
- `Storm.hungUpstream(app, pattern)` menerima request `Http` ke URL tersebut
  dan tidak pernah menjawab, juga bila `Http.fake` punya jawaban untuknya,
  sehingga yang terlihat adalah timeout yang dipasang kode Anda.

`end()` mengakhiri gangguan sebelum test selesai; panggil sebelum
`assertDatabaseHas`, yang juga akan menemui pool penuh. `hits` menghitung
berapa kali aplikasi terkena gangguan itu, sehingga test yang tidak pernah
mengenainya tidak lolos secara kebetulan; nilainya null untuk Redis yang
menolak koneksi, karena di sana tidak ada yang menghitung.

## Di browser (Playwright)
<!-- sha256:eaafdaa6edca -->

`TestClient` menguji aplikasi dari dalam. Suite end-to-end mengujinya dari
luar, seperti yang dilihat browser dan HTTP client: halaman tampil tanpa
error di console, header terkirim, token dari login membuka
`/api/auth/me` sampai logout, dan login keenam dalam satu menit dijawab
429. Daravel memakai [Playwright](https://playwright.dev) (Laravel memakai
Dusk), yang membutuhkan Node.js 20+:

```bash
dartisan e2e:install            # tests/e2e: konfigurasi dan spec
cd tests/e2e && npm install && npx playwright install chromium
dartisan test:e2e --serve       # menyalakan aplikasi dengan database baru, lalu menjalankan suite
```

`--serve` menjalankan `migrate:fresh --seed` pada `database/e2e.sqlite` dan
`serve` di port 8000 (`--port`), dan memakai ulang server yang sudah
berjalan di sana, kecuali bila `CI` diisi. `--serve` selalu memakai file SQLite tersebut
(`E2E_DATABASE` menunjuk file lain), bukan database di `.env`, sehingga tidak
bisa menghapus tabel yang dipakai bersama Laravel; proyek yang migrasinya
membutuhkan PostgreSQL atau MySQL menguji server yang sudah berjalan dengan
`--url`. Untuk server lain, situs DDEV atau staging: `dartisan
test:e2e --url=https://shop.ddev.site` (sertifikat TLS lokal diterima).
`--api` hanya menjalankan spec `*.api.spec.ts`, lewat HTTP tanpa browser;
`--ui` membuka UI mode Playwright; argumen setelah `--` diteruskan ke
Playwright (`dartisan test:e2e -- -g login`). `dartisan make:e2e Checkout`
menambahkan `specs/web/checkout.spec.ts`, dan `--api` membuat spec API.

Spec-spec ini memakai satu server bersama, jadi berjalan di satu worker:
database dan rate limit-nya adalah yang sebenarnya (lima registrasi per
menit per IP di project baru). Suite di starter berjalan di CI pada
setiap commit.

## Test konformansi
<!-- sha256:e0922216b728 -->

`package:daravel_test/conformance.dart` menyediakan kontrak wire Laravel 12
sebagai matcher, sehingga aplikasi bisa membuktikan bahwa aplikasinya masih
"berbicara" Laravel:

```dart
import 'package:daravel_test/conformance.dart';

expect(
  response.json,
  isLaravelValidationError({
    'email': ['The email field is required.'],
  }),
);
expect(response.json, isLaravelErrorBody(LaravelContract.unauthenticated));
expect(token, matches(LaravelContract.sanctumPlainTextToken));
expect(body, isLaravelLengthAwarePaginator());
```

`isLaravelLengthAwarePaginator()` memeriksa body `paginate()` sebagaimana
`COMPAT_LARAVEL_VERSION` aplikasi menuliskannya: Laravel 12 dan 13 memberi
setiap tautan kecuali pemisah `...` sebuah `page`, Laravel 8 sampai 11
tidak. Di luar aplikasi, matcher ini memeriksa bentuk Laravel 12. Berikan
versinya untuk memeriksa versi lain:
`isLaravelLengthAwarePaginator(laravelCompat: 10)`. Matcher ini juga
memeriksa `from`, `to`, dan `last_page`, URL halaman pertama, terakhir,
sebelumnya, dan berikutnya, tautan halaman yang berbeda-beda, dan tautan
mana yang `active`. Matcher ini mengharapkan jendela bawaan Laravel, tiga
halaman di setiap sisi halaman saat ini, sehingga paginator yang dibuat
dengan `onEachSide` lain tidak cocok.

Proyek baru menyertakan `test/conformance/` dan `dart_test.yaml`; jalankan
dengan `dartisan test --conformance`.

## Padanan Laravel
<!-- sha256:045a5b08d741 -->

Bagian lain dari Laravel yang ikut didukung, beserta API yang bisa dicari di pub.dev.

| Laravel | Daravel | API | Catatan |
| :-- | :-- | :-- | :-- |
| `$this->actingAs($user)` | `client.actingAs(user)` | `TestClient.actingAs` |  |
| `->assertOk() / assertCreated() / assertUnprocessable()` | `.assertOk() / .assertCreated() / .assertUnprocessable()` | `TestResponse.assertUnprocessable` |  |
| `$this->artisan('stock:report', ['--next' => true])->assertExitCode(0)` | `(await db.dartisan(commands, ['stock:report', '--next'])).assertExitCode(0)` | `DatabaseTestHarness.dartisan` | Di aplikasi dan transaksi milik test; `dartisan(app, commands, args)` tanpa `refreshDatabase`. |
| `->expectsQuestion($q, $a) / expectsConfirmation / expectsChoice` | `.expectsQuestion(q, a) / expectsConfirmation / expectsChoice` | `PendingCommand.expectsQuestion` | Sebelum `await`, sesuai urutan pertanyaan command. |
| `->expectsOutput / doesntExpectOutput / expectsOutputToContain / expectsTable / assertSuccessful` | `.expectsOutput / doesntExpectOutput / expectsOutputToContain / expectsTable / assertSuccessful` | `CommandResult.expectsTable` | Setelah `await`; stderr punya sendiri (`expectsErrorOutput`). |
| `->assertJsonMissingPath('data.password')` | `.assertJsonMissingPath('data.password')` | `TestResponse.assertJsonMissingPath` | `.assertJsonPathExists('data.deleted_at')` mewajibkan sebuah field, juga yang `null`, yang tidak diperiksa `assertJsonPath(path, null)`. |
