<!-- source: README.md -->
<!-- sha256:1335c3d68a9e -->
<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/daravel-dev/daravel/main/docs/brand/svg/daravel-logo-horizontal-on-dark.svg">
    <img src="https://raw.githubusercontent.com/daravel-dev/daravel/main/docs/brand/svg/daravel-logo-horizontal-on-light.svg" alt="Daravel Framework" height="84">
  </picture>
</p>

<p align="center">
  <a href="https://github.com/daravel-dev/daravel/blob/main/packages/daravel/README.md">English</a> · Bahasa Indonesia
</p>

<p align="center">
  <strong>Write like Laravel. Build with Dart. Accelerated by Rust.</strong><br>
  Framework web Dart yang serba lengkap: aplikasi Anda dikompilasi menjadi bundle native yang tinggal disalin ke server.<br>
  <em>Framework backend terinspirasi Laravel untuk Dart dengan routing, validasi, ORM, autentikasi, queue, dan kompatibilitas format.</em><br>
  Bagian Rust-nya adalah core HTTP native opsional, <a href="https://github.com/daravel-dev/daravel/blob/main/docs/guide/id/deployment.md#core-milik-daravel-sendiri">masih eksperimental dan aktif lewat satu setelan</a>.
</p>

<p align="center">
  <a href="https://daravel.dev/id/index.html"><img src="https://img.shields.io/badge/website-daravel.dev-FF2D20?logo=globe&logoColor=white" alt="Website Resmi"></a>
  <a href="https://pub.dev/packages/daravel"><img src="https://img.shields.io/pub/v/daravel.svg?label=pub.dev&color=0175C2&logo=dart&logoColor=white" alt="Versi pub.dev"></a>
  <a href="https://pub.dev/packages/daravel/score"><img src="https://img.shields.io/pub/points/daravel?color=16A34A&label=pub%20points" alt="Poin Pub"></a>
  <a href="https://pub.dev/packages/daravel"><img src="https://img.shields.io/pub/popularity/daravel?color=blue" alt="Popularitas"></a>
  <a href="https://github.com/daravel-dev/daravel/actions/workflows/ci.yml"><img src="https://github.com/daravel-dev/daravel/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="https://dart.dev"><img src="https://img.shields.io/badge/Dart-%5E3.14-0175C2?logo=dart&logoColor=white" alt="Dart ^3.14"></a>
  <a href="https://dart.dev/tools/dart-build"><img src="https://img.shields.io/badge/AOT-native%20bundle-16A34A" alt="AOT native"></a>
  <a href="https://opensource.org/licenses/MIT"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="Lisensi: MIT"></a>
</p>

<p align="center">
  <a href="https://daravel.dev/id/index.html">Dokumentasi</a> ·
  <a href="#mengapa-daravel">Mengapa Daravel</a> ·
  <a href="#laravel--daravel-sekilas">Laravel ↔ Daravel</a> ·
  <a href="#fitur-lengkap-bawaan">Fitur</a> ·
  <a href="#mulai-cepat">Mulai Cepat</a> ·
  <a href="#ekosistem-daravel">Ekosistem</a>
</p>

---

## Tentang Daravel
<!-- sha256:7b6bc6387d85 -->

**Daravel** menghadirkan pengalaman developer (*DX*) dari **Laravel** ke ekosistem Dart dan Flutter. Daravel memadukan sintaks elegan dan konvensi *batteries-included* dengan keunggulan teknis runtime Dart: **kompilasi AOT ke bundle native yang mandiri**, *type-safety* dari rute hingga database, serta **konkurensi multi-isolate** di seluruh core CPU pada satu port.

Daravel dirancang untuk **berjalan berdampingan dengan Laravel di database yang sama**: format JSON error, paginasi, token Sanctum, hash bcrypt `$2y$`, payload `Crypt`, dan tabel-tabel framework memakai format wire dan penyimpanan Laravel 12, yang dikunci oleh rangkaian uji konformansi.

> **Berikan dokumentasi Daravel ke coding agent Anda.** Panduannya adalah server MCP di
> `https://mcp.daravel.dev/mcp`: gratis, tanpa akun, read-only, dalam bahasa Inggris dan
> Indonesia, panduan terbaru, dari branch main. Di Claude Code:
> `claude mcp add --scope user --transport http daravel-docs https://mcp.daravel.dev/mcp`. Client lain
> menerima URL-nya sebagai server remote (Streamable HTTP);
> [mcp.daravel.dev](https://mcp.daravel.dev) menjelaskan sisanya. Di dalam proyek,
> `dartisan mcp:serve` adalah padanan lokalnya yang juga mengenal proyek itu sendiri.

---

## Mengapa Daravel?
<!-- sha256:0c3215d68b1e -->

<p align="center"><img src="https://raw.githubusercontent.com/daravel-dev/daravel/main/docs/brand/svg/daravel-runtime.svg" alt="Graf node runtime Daravel. Client mencapai reverse proxy lewat HTTPS; proxy meneruskan HTTP ke port 8000, yang di-bind oleh setiap worker isolate dengan shared: true, sehingga sistem operasi memberikan setiap koneksi ke satu worker. Setiap worker menjalankan router, middleware, dan handler, memberi setiap request scope Zone untuk facade Auth, DB, Cache, dan Log serta DB.transaction, dan membuka koneksi database sendiri. Di main isolate, supervisor menjalankan, menjalankan ulang, menuntaskan, dan me-restart worker, dan coordinator menjaga rate limit fixed-window, nilai dan lock cache store process, denylist JWT, metrik gabungan, fan-out broadcast, dan anggota presence untuk semua worker. Redis atau database bersifat opsional, untuk beberapa server atau --processes." width="100%"></p>

*Setiap worker mem-bind port 8000 dengan `shared: true`, sehingga sistem operasi, bukan
supervisor, yang memberikan setiap koneksi ke sebuah worker. Supervisor dan coordinator berada di
main isolate; dengan `--processes=P`, masing-masing dari P proses punya coordinator sendiri.*

1. **Satu bundle native.** `dartisan build` mengompilasi aplikasi ahead-of-time menjadi kode
   mesin, dengan SQLite disertakan lewat build hook. Server tidak butuh Dart SDK, PHP-FPM, runtime
   Node.js, maupun source code. Server menjawab request pertamanya sekitar 11 ms setelah
   dijalankan, dan worker isolate berbagi kode yang sudah dikompilasi: sekitar 23 MB memori saat
   idle dengan satu worker, 25 MB dengan empat.
2. **Tanpa reflection, tanpa langkah code generation.** `dart:mirrors` tidak ada di biner AOT, dan
   Daravel juga tidak butuh `build_runner`. `dartisan make:*` dan `model:sync` menulis Dart biasa
   ke registry dan region accessor yang eksplisit, sehingga compiler melihat persis kode yang Anda
   baca.
3. **Semua core di satu port, sebelum Anda butuh Redis.** `serve --isolates=N` menjalankan
   supervisor yang menjalankan ulang worker yang crash, berhenti bila crash terus berulang, dan
   menuntaskan request yang sedang berjalan saat `SIGTERM`. Coordinator di isolate supervisor
   menjaga rate limit fixed-window ala Laravel, serta lock dan nilai di cache store `process`,
   tetap benar di semua worker; lease lokal menjauhkan route yang di-throttle dari jalur panas
   coordinator. State itu milik
   satu server: lintas beberapa server atau container, store yang sama berpindah ke
   `daravel_redis` atau database.
4. **State request tetap di request-nya.** Setiap request, job, dan command berjalan di scope
   `Zone`-nya sendiri, dan facade (`Auth`, `DB`, `Cache`, `Log`) me-resolve dari scope itu.
   `DB.transaction` juga sadar zone: pemanggilan bersarang menjadi savepoint, job di queue dan
   event `dispatchAfterCommit` menunggu commit terluar dan dibuang saat rollback, dan di SQLite
   request lain menunggu transaksi yang terbuka alih-alih berjalan di dalamnya.
5. **Berjalan berdampingan dengan Laravel di database yang sama.** Hash bcrypt `$2y$`, payload
   `Crypt` (AES-256-CBC atau GCM, dengan rotasi `APP_PREVIOUS_KEYS`), personal access token
   Sanctum, JSON 422 dan paginator, resource, serta tabel `migrations`, `cache`, `jobs`, dan
   `failed_jobs` mengikuti Laravel 12, dan queue worker Daravel membiarkan job Laravel. Ini
   berlaku di SQLite, PostgreSQL, MySQL, dan MariaDB, dan dikunci oleh suite konformansi.
   Pindahkan aplikasi [endpoint demi endpoint](https://daravel.dev/docs/1.x/id/migrating-from-laravel.html).
6. **Route yang mendokumentasikan dirinya sendiri.**
   `router.postValidated('/posts', const StorePostRequest(), posts.store)` dan `.returns(PostResource.schema)`
   membuat kernel menjawab 403/422 sebelum handler berjalan, memberi handler input bertipenya, dan
   menjadi masukan `dartisan openapi:generate`, yang mengubah rule Laravel yang sama
   (`required|email|max:255`, `items.*.id`, `confirmed`) menjadi OpenAPI 3.1.
7. **Pengaman bawaan.** Hashing password (bcrypt, Argon2id, PBKDF2) berjalan di compute isolate,
   sehingga lonjakan login tidak memblokir event loop. `dartisan lint` menolak interpolasi string
   SQL, `dart:mirrors`, `print`, dan static yang bisa diubah di kode aplikasi, serta kelas yang
   tertinggal dari registry. Suite regresi keamanan dan suite konformansi berjalan di CI.

Diukur, bukan diklaim:
[`bench/`](https://github.com/daravel-dev/daravel/blob/main/bench/README.md) mem-build server
secara AOT dan melaporkan setiap skenario relatif terhadap server `dart:io` polos di run yang sama. Angka di atas adalah
median dari tiga kali menjalankan workflow benchmark (31 Desember 2026, 1.36.2) di runner Linux
GitHub Actions dengan 4 CPU, tempat generator beban berbagi mesin yang sama. Di sana `GET /ping`
Daravel mencapai 105% throughput `dart:io` polos dengan satu isolate dan 113% dengan empat (tiap
run memberi 82% sampai 105% dan 97% sampai 129%), dan pada engine native 2,8 dan 2,0 kalinya.
[Halaman benchmark](https://github.com/daravel-dev/daravel/blob/main/docs/guide/id/benchmarks.md)
menyandingkan kedua engine dengan Laravel, klasik dan di Octane, Laravel Go, dan Laravel Rust,
dengan database di jalurnya.

---

## Laravel ↔ Daravel Sekilas
<!-- sha256:397284a8f1c4 -->

Daravel mempertahankan konvensi, semantik, dan pola desain Laravel, hanya menyesuaikan sintaks ke Dart modern yang ekspresif:

| Laravel 12 (PHP) | Daravel (Dart) |
| :--- | :--- |
| `Route::post('/posts', [PostController::class, 'store'])` | `router.postValidated('/posts', const StorePostRequest(), posts.store)` |
| `->middleware(['auth:sanctum', 'throttle:api'])` | `.middleware([Mw.auth(['sanctum']), Mw.throttle('api')])` |
| `public function rules(): array { return ['title' => 'required\|max:120']; }` | `Map<String, Object> rules(Request request) => {'title': Rules.required().max(120)};` |
| `$request->validate(['title' => 'required\|max:120'])` | `await request.validate({'title': Rules.required().max(120)})` |
| `$request->validated()['title']` | `data.title` (input bertipe dari `postValidated`) |
| `User::where('active', true)->paginate(15)` | `await User.where(User.cols.active.eq(true)).paginate(perPage: 15)` |
| `DB::transaction(fn () => $post->save())` | `await DB.transaction(() => post.save())` |
| `UserRegistered::dispatch($user)` | `await Event.dispatch(UserRegistered(user))` |
| `return new PostResource($post)` | `return PostResource(post)` |
| `Auth::user()` / `Auth::id()` | `await Auth.user<User>()` / `await Auth.id()` |
| `Cache::remember('stats', 3600, fn () => Stats::compute())` | `await Cache.remember('stats', 60.minutes, Stats.compute)` |

---

## Fitur Lengkap Bawaan
<!-- sha256:131bf1ac6300 -->

Test suite Daravel mengompilasi dan menjalankan kode di bawah ini (`test/docs/package_readme_examples_test.dart`).

### 1. Routing Deklaratif, Validasi Otomatis & OpenAPI
<!-- sha256:60d8963046e0 -->

<!-- include: packages/daravel/test/docs/package_readme_examples_test.dart#readme-routes -->
```dart
// routes/api.dart
router
    .postValidated(
      '/assessments',
      const StoreAssessmentRequest(),
      assessments.store,
    )
    .middleware([
      Mw.auth(['sanctum']),
      Mw.throttleLimit(maxAttempts: 60),
    ])
    .returns(AssessmentResource.schema, status: 201);
```
<!-- /include -->

### 2. ORM Ala Eloquent, Savepoint & Job Setelah Commit
<!-- sha256:da550075ffc2 -->

`StoreAssessmentInput` adalah input bertipe dari `StoreAssessmentRequest`. `dartisan request:sync` menulisnya dari konstanta `Field` request tersebut, satu getter untuk masing-masing (`data.title`, `data.score`, `data.email`).

<!-- include: packages/daravel/test/docs/package_readme_examples_test.dart#readme-store -->
```dart
// lib/app/http/controllers/assessment_controller.dart
Future<Object?> store(Request request, StoreAssessmentInput data) async {
  final assessment = await DB.transaction(() async {
    final assessment = await Assessment.createWith(
      title: data.title,
      score: data.score,
      email: data.email,
    );

    // A nested transaction is a savepoint.
    await DB.transaction(
      () => Audit.createWith(assessmentId: assessment.id, event: 'created'),
    );

    // Pushed after the outer commit, and not at all on a rollback.
    await Queue.dispatch(SendAssessmentReport(assessment.id));

    return assessment;
  });

  return AssessmentResource(assessment); // 201 Created
}
```
<!-- /include -->

### 3. Background Queue & Worker Asinkron
<!-- sha256:7ca733740a16 -->

<!-- include: packages/daravel/test/docs/package_readme_examples_test.dart#readme-job -->
```dart
// lib/app/jobs/send_assessment_report.dart
final class SendAssessmentReport extends Job {
  const SendAssessmentReport(this.assessmentId);

  final int assessmentId;

  @override
  String get jobName => 'send-assessment-report';

  @override
  int get tries => 3;

  @override
  List<Duration> get backoff => [5.seconds, 30.seconds];

  @override
  Map<String, Object?> toJson() => {'assessment_id': assessmentId};

  @override
  Future<void> handle(JobContext ctx) async {
    final assessment = await Assessment.findOrFail(assessmentId);

    await Mail.to(assessment.email).send(AssessmentReportMail(assessment));
  }
}
```
<!-- /include -->

### 4. Broadcasting Real-Time lewat Server-Sent Events (SSE)
<!-- sha256:1b44518c6bd2 -->

<!-- include: packages/daravel/test/docs/package_readme_examples_test.dart#readme-sse -->
```dart
// routes/web.dart
router.get('/live-scores', (request) async {
  final scores = await Broadcast.subscribe('scores');

  return Response.sse(scores.messages);
});
```
<!-- /include -->

---

## Mulai Cepat
<!-- sha256:572fa8ee1300 -->

### Opsi A: Menggunakan Dartisan CLI (Direkomendasikan)
<!-- sha256:f28a5cf04e5d -->

```bash
# 1. Install Dartisan secara global
dart pub global activate dartisan_cli

# 2. Buat proyek Daravel baru
dartisan new my_app
cd my_app

# 3. Jalankan migrasi dan seeder database
dartisan migrate --seed

# 4. Jalankan dev server dengan Hot Reload
dartisan serve --watch
```

### Opsi B: Tambahkan ke Proyek Dart yang Ada
<!-- sha256:7dd8ddc0bb3a -->

```bash
dart pub add daravel
```

Buat file `bin/server.dart`:

<!-- include: packages/daravel/test/docs/package_readme_server.dart#readme-server -->
```dart
import 'dart:io';

import 'package:daravel/daravel.dart';

Application createApp() => Application.configure(basePath: '.')
    .withRouting(
      api: (router) {
        router.get('/ping', (_) => {'status': 'ok', 'framework': 'Daravel'});
        router.post('/echo', (request) async {
          final data = await request.validate({
            'message': Rules.required().string(),
          });
          return data.toMap();
        });
      },
    )
    .create();

Future<void> main() async {
  exitCode = await Application.serveWith(createApp);
}
```
<!-- /include -->

Jalankan:

```bash
dart run bin/server.dart
```

---

## Ekosistem Daravel
<!-- sha256:bb3d8ac7a5d8 -->

Daravel dirancang modular dengan pustaka-pustaka resmi yang terpadu:

| Paket | pub.dev | Deskripsi |
| :--- | :--- | :--- |
| **[`daravel`](https://pub.dev/packages/daravel)** | [![pub](https://img.shields.io/pub/v/daravel.svg)](https://pub.dev/packages/daravel) | Core framework: Router, ORM, Auth, Queues, Mail, Cache, Supervisor |
| **[`dartisan_cli`](https://pub.dev/packages/dartisan_cli)** | [![pub](https://img.shields.io/pub/v/dartisan_cli.svg)](https://pub.dev/packages/dartisan_cli) | CLI developer tool: generator, dev server, mesin migrasi, native builds |
| **[`daravel_test`](https://pub.dev/packages/daravel_test)** | [![pub](https://img.shields.io/pub/v/daravel_test.svg)](https://pub.dev/packages/daravel_test) | Testing toolkit: `TestClient`, fakes database, konformansi Laravel |
| **[`daravel_lints`](https://pub.dev/packages/daravel_lints)** | [![pub](https://img.shields.io/pub/v/daravel_lints.svg)](https://pub.dev/packages/daravel_lints) | Aturan lint AST terhadap reflection, interpolasi SQL, dan kebocoran memori |
| **[`daravel_mysql`](https://pub.dev/packages/daravel_mysql)** | [![pub](https://img.shields.io/pub/v/daravel_mysql.svg)](https://pub.dev/packages/daravel_mysql) | Driver MySQL & MariaDB berkinerja tinggi |
| **[`daravel_permission`](https://pub.dev/packages/daravel_permission)** | [![pub](https://img.shields.io/pub/v/daravel_permission.svg)](https://pub.dev/packages/daravel_permission) | Role & permission di database pada tabel spatie/laravel-permission |
| **[`daravel_teorion`](https://pub.dev/packages/daravel_teorion)** | [![pub](https://img.shields.io/pub/v/daravel_teorion.svg)](https://pub.dev/packages/daravel_teorion) | Query filter dari request dengan whitelist (laravel-teorion) |
| **[`daravel_livekit`](https://pub.dev/packages/daravel_livekit)** | [![pub](https://img.shields.io/pub/v/daravel_livekit.svg)](https://pub.dev/packages/daravel_livekit) | SDK server LiveKit: access token, room dan participant, webhook terverifikasi |
| **[`daravel_redis`](https://pub.dev/packages/daravel_redis)** | [![pub](https://img.shields.io/pub/v/daravel_redis.svg)](https://pub.dev/packages/daravel_redis) | Redis & Valkey lintas server: cache, lock, rate limit, queue, broadcasting |
| **[`daravel_postgres`](https://pub.dev/packages/daravel_postgres)** | [![pub](https://img.shields.io/pub/v/daravel_postgres.svg)](https://pub.dev/packages/daravel_postgres) | Driver PostgreSQL dengan dukungan binary float8 |
| **[`daravel_sqlite`](https://pub.dev/packages/daravel_sqlite)** | [![pub](https://img.shields.io/pub/v/daravel_sqlite.svg)](https://pub.dev/packages/daravel_sqlite) | Driver SQLite bawaan dengan build hook native |

---

## Dokumentasi & Komunitas
<!-- sha256:2a067d623efb -->

Dokumentasi lengkap dan panduan interaktif tersedia di situs resmi:
👉 **[https://daravel.dev](https://daravel.dev)**

- [Panduan Memulai & Instalasi](https://daravel.dev/docs/1.x/id/getting-started.html)
- [Routing & Middleware](https://daravel.dev/docs/1.x/id/routing.html)
- [Validasi & Form Request](https://daravel.dev/docs/1.x/id/validation.html)
- [Database & ORM Eloquent](https://daravel.dev/docs/1.x/id/database.html)
- [Autentikasi & Token Sanctum](https://daravel.dev/docs/1.x/id/auth.html)
- [Tabel Paritas Laravel ⇄ Daravel](https://daravel.dev/docs/1.x/id/parity.html)
- [Migrasi dari Laravel (Strangler Fig)](https://daravel.dev/docs/1.x/id/migrating-from-laravel.html)

## Lisensi & Trademark
<!-- sha256:37248ff37d47 -->

- **Lisensi:** Perangkat lunak open-source berlisensi [MIT License](https://github.com/daravel-dev/daravel/blob/main/LICENSE).
- **Trademark:** "Laravel" adalah merek dagang dari Laravel Holdings Inc. "Dart" dan "Flutter" adalah merek dagang dari Google LLC. Daravel adalah proyek open-source independen dan tidak terafiliasi dengan Laravel Holdings Inc. maupun Google LLC.
