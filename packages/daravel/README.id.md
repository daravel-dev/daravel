<!-- source: README.md sha256:ed99c61a1d94 -->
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
  <strong>Framework web Dart yang serba lengkap: aplikasi Anda dikompilasi menjadi satu binary native.</strong><br>
  <em>Framework backend terinspirasi Laravel untuk Dart dengan routing, validasi, ORM, autentikasi, queue, dan kompatibilitas format.</em>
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

**Daravel** menghadirkan pengalaman developer (*DX*) terbaik dari **Laravel 11/12** ke ekosistem Dart dan Flutter. Daravel memadukan sintaks elegan dan konvensi *batteries-included* dengan keunggulan teknis runtime Dart: **kompilasi AOT ke satu biner native**, *type-safety* dari rute hingga database, serta **konkurensi multi-isolate** di seluruh core CPU pada satu port.

Daravel dirancang untuk **berjalan berdampingan dengan Laravel di database yang sama**: format JSON error, paginasi, token Sanctum, hash bcrypt `$2y$`, payload `Crypt`, dan tabel-tabel framework menggunakan format identik yang dikunci oleh rangkaian uji konformansi.

> **Berikan dokumentasi Daravel ke coding agent Anda.** Panduannya adalah server MCP di
> `https://mcp.daravel.dev/mcp`: gratis, tanpa akun, read-only, dalam bahasa Inggris dan
> Indonesia, panduan terbaru, dari branch main. Di Claude Code:
> `claude mcp add --scope user --transport http daravel-docs https://mcp.daravel.dev/mcp`. Client lain
> menerima URL-nya sebagai server remote (Streamable HTTP);
> [mcp.daravel.dev](https://mcp.daravel.dev) menjelaskan sisanya. Di dalam proyek,
> `dartisan mcp:serve` adalah padanan lokalnya yang juga mengenal proyek itu sendiri.

---

## Mengapa Daravel?

```
┌────────────────────────────────────────────────────────────────────────┐
│                      ARSITEKTUR RUNTIME DARAVEL                        │
├────────────────────────────────────────────────────────────────────────┤
│                                                                        │
│   HTTP Client Request  ──►  [:8000] Supervisor Engine                  │
│                                      │                                 │
│        ┌─────────────────────────────┼─────────────────────────────┐   │
│        ▼                             ▼                             ▼   │
│   Worker Isolate #1             Worker Isolate #2             Worker #N│
│   ┌─────────────────┐           ┌─────────────────┐          ┌────────┐│
│   │ Zone Request    │           │ Zone Request    │          │  Zone  ││
│   │ ├─ Auth Context │           │ ├─ Auth Context │          │ Request││
│   │ ├─ DB Tx / Save │           │ ├─ DB Tx / Save │          │ Context││
│   │ └─ Response     │           │ └─ Response     │          │        ││
│   └────────┬────────┘           └────────┬────────┘          └───┬────┘│
│            │                             │                       │     │
│            └──────────────────────┬──────┴───────────────────────┘     │
│                                   ▼                                    │
│                     Coordinator Isolate (Shared RAM)                   │
│                     ├─ Atomic Locks (tanpa butuh Redis)                │
│                     ├─ Fixed-Window Rate Limiter & Leases              │
│                     └─ L1 Near-Cache & Multi-Worker State              │
│                                                                        │
└────────────────────────────────────────────────────────────────────────┘
```

1. **⚡ Satu Bundle Native (Cold Boot 14 ms & 11 MB RAM):**  
   `dartisan build` mengompilasi seluruh aplikasi menjadi kode mesin AOT dengan SQLite tersemat via native build hooks. Server tidak memerlukan Dart SDK, runtime Node.js, maupun PHP-FPM.
2. **🛡️ Tanpa Reflection, Tanpa `build_runner`:**  
   Tidak ada langkah *code generation* yang memakan waktu. CLI menulis kode Dart murni yang eksplisit sehingga langsung terbaca oleh compiler.
3. **🚀 Semua Core di Satu Port Tanpa Redis:**  
   Supervisor isolate mengatur worker isolate dengan auto-respawn saat terjadi *crash* dan penutupan *graceful* pada `SIGTERM`. Coordinator isolate menjaga lock atomik, rate limit, dan cache di memori antar-worker tanpa Redis.
4. **🔒 Isolasi State Berbasis `Zone`:**  
   Setiap request, background job, dan perintah CLI berjalan di dalam scope `Zone` masing-masing. Facade (`Auth`, `DB`, `Cache`, `Log`) meresolve state per-request. Transaksi `DB.transaction` mendukung nested savepoints dan dispatch after-commit.
5. **🤝 100% Koeksistensi dengan Laravel:**  
   Bermigrasi dari Laravel [endpoint demi endpoint](https://daravel.dev/id/migrating-from-laravel.html) di balik reverse proxy. Kedua framework dapat membaca dan menulis ke database SQLite, PostgreSQL, atau MySQL yang sama.
6. **📖 Route yang Mendokumentasikan Dirinya Sendiri:**  
   `router.postValidated('/posts', const StorePostRequest(), posts.store)` memvalidasi request sebelum handler berjalan dan memberi handler input bertipenya; bersama `.returns(PostResource.schema)`, deklarasi yang sama menghasilkan dokumentasi OpenAPI 3.1 interaktif.
7. **📱 Integrasi Klien Flutter Full-Stack:**  
   `dartisan client:flutter` menghasilkan client API Dart/Flutter bertipe dengan aturan validasi server yang langsung aktif di perangkat mobile.

---

## Laravel ↔ Daravel Sekilas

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

Test suite Daravel mengompilasi dan menjalankan kode di bawah ini (`test/docs/package_readme_examples_test.dart`).

### 1. Routing Deklaratif, Validasi Otomatis & OpenAPI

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

### Opsi A: Menggunakan Dartisan CLI (Direkomendasikan)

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

Dokumentasi lengkap dan panduan interaktif tersedia di situs resmi:
👉 **[https://daravel.dev](https://daravel.dev)**

- [Panduan Memulai & Instalasi](https://daravel.dev/id/getting-started.html)
- [Routing & Middleware](https://daravel.dev/id/routing.html)
- [Validasi & Form Request](https://daravel.dev/id/validation.html)
- [Database & ORM Eloquent](https://daravel.dev/id/database.html)
- [Autentikasi & Token Sanctum](https://daravel.dev/id/auth.html)
- [Tabel Paritas Laravel ⇄ Daravel](https://daravel.dev/id/parity.html)
- [Migrasi dari Laravel (Strangler Fig)](https://daravel.dev/id/migrating-from-laravel.html)

## Lisensi & Trademark

- **Lisensi:** Perangkat lunak open-source berlisensi [MIT License](https://github.com/daravel-dev/daravel/blob/main/LICENSE).
- **Trademark:** "Laravel" adalah merek dagang dari Laravel Holdings Inc. "Dart" dan "Flutter" adalah merek dagang dari Google LLC. Daravel adalah proyek open-source independen dan tidak terafiliasi dengan Laravel Holdings Inc. maupun Google LLC.
