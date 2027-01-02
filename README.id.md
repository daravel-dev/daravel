<!-- source: README.md -->
<!-- sha256:525c01003382 -->
<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/brand/svg/daravel-logo-horizontal-on-dark.svg">
    <img src="docs/brand/svg/daravel-logo-horizontal-on-light.svg" alt="Daravel" height="96">
  </picture>
</p>

<p align="center">
  <a href="README.md">English</a> · Bahasa Indonesia
</p>

<p align="center">
  <strong>Write like Laravel. Build with Dart. Accelerated by Rust.</strong><br>
  Framework web Dart yang serba lengkap: aplikasi Anda dikompilasi menjadi bundle native yang tinggal disalin ke server.<br>
  Bagian Rust-nya adalah core HTTP native opsional, <a href="docs/guide/id/deployment.md#core-milik-daravel-sendiri">masih eksperimental dan aktif lewat satu setelan</a>.
</p>

<p align="center">
  <a href="https://daravel.dev"><img src="https://img.shields.io/badge/website-daravel.dev-0175C2" alt="Website"></a>
  <a href="https://github.com/daravel-dev/daravel/actions/workflows/ci.yml"><img src="https://github.com/daravel-dev/daravel/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="https://dart.dev"><img src="https://img.shields.io/badge/Dart-%5E3.14-0175C2?logo=dart&logoColor=white" alt="Dart ^3.14"></a>
  <a href="https://dart.dev/tools/dart-build"><img src="https://img.shields.io/badge/AOT-native%20bundle-16A34A" alt="AOT native bundle"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-blue.svg" alt="License: MIT"></a>
  <a href="https://pub.dev/packages/daravel"><img src="https://img.shields.io/pub/v/daravel?include_prereleases&label=pub.dev" alt="pub.dev version"></a>
  <a href="https://pub.dev/publishers/framework.daravel.dev"><img src="https://img.shields.io/pub/publisher/daravel" alt="pub.dev publisher"></a>
  <a href="https://github.com/sponsors/daravel-dev"><img src="https://img.shields.io/badge/Sponsor-@daravel--dev-ea4aaa?logo=github-sponsors&logoColor=white" alt="Sponsor daravel-dev"></a>
</p>

<p align="center">
  <a href="https://daravel.dev">Website</a> ·
  <a href="#tentang-daravel">Tentang</a> ·
  <a href="#mengapa-daravel">Mengapa Daravel</a> ·
  <a href="#fitur">Fitur</a> ·
  <a href="#laravel--daravel-sekilas">Laravel ↔ Daravel</a> ·
  <a href="#mulai-cepat">Mulai cepat</a> ·
  <a href="#struktur-proyek">Struktur</a> ·
  <a href="#cli-dartisan">dartisan</a> ·
  <a href="https://daravel.dev/id/index.html">Dokumentasi</a> ·
  <a href="#roadmap">Roadmap</a> ·
  <a href="#proses-desain">Desain</a> ·
  <a href="#brand">Brand</a>
</p>

---

## Tentang Daravel
<!-- sha256:a58b83b4b924 -->

Route ekspresif, form request bertipe, ORM bergaya Eloquent, token Sanctum, queue, WebSocket, dan
server MCP, ditulis dalam Dart biasa dan dikompilasi AOT menjadi bundle native yang mandiri. Daravel
menyala dalam sekitar 11 ms, mendukung hot reload saat pengembangan, berjalan berdampingan di
database Laravel yang sudah ada, dan diskalakan ke semua core CPU di satu server sebelum Anda
butuh Redis, lalu beralih ke `daravel_redis` saat skala horizontal lintas server.

> README ini menjelaskan `main`. Di 1.38.0 sebuah request membutuhkan kerja lebih sedikit daripada di
> 1.37, server tetap menjawab saat diserbu request, job tidak gagal hanya karena database atau Redis
> hilang sebentar, pengaturan yang tidak mungkin benar disebut saat server mulai, dan `dartisan down`
> juga menahan queue worker dan scheduler ([roadmap](#roadmap)). Untuk upgrade dari 1.37, tulis
> `^1.38.0` untuk `daravel` dan untuk setiap paket Daravel lain yang dipakai aplikasi, dan baca dulu
> [Upgrade ke 1.38](docs/guide/id/upgrading.md): halaman itu menunjukkan apa yang perlu dicari di
> mailable yang masuk queue, di skrip deploy, dan di `.env`.

> [!TIP]
> **Berikan dokumentasi Daravel ke coding agent Anda.** Panduannya adalah server MCP di
> `https://mcp.daravel.dev/mcp`: gratis, tanpa akun, read-only, dalam bahasa Inggris dan
> Indonesia, panduan terbaru, dari branch main. Di Claude Code:
> `claude mcp add --scope user --transport http daravel-docs https://mcp.daravel.dev/mcp`. Client lain
> menerima URL-nya sebagai server remote (Streamable HTTP);
> [mcp.daravel.dev](https://mcp.daravel.dev) menjelaskan sisanya. Di dalam proyek,
> `dartisan mcp:serve` adalah padanan lokalnya yang juga mengenal proyek itu sendiri.

Selama ini tim backend harus memilih di antara dua kutub: **framework dinamis** seperti Laravel
di PHP (ergonomi developer yang tak tertandingi dan fitur lengkap sejak awal, dibayar dengan error tipe
yang baru muncul saat runtime, beban per-request PHP-FPM, dan worker yang tertahan oleh stream
panjang) atau **stack web sistem** di Rust dan Go (satu biner yang cepat dan hemat memori,
dibayar dengan kerumitan borrow checker, siklus kompilasi yang lambat, atau ekosistem penuh
boilerplate yang dirakit sendiri).

**Daravel berdiri di titik puncak di antara keduanya.** Dibangun di atas Dart 3.14, Daravel
mempertahankan kosakata, struktur direktori, serta kontrak wire dan database Laravel, dan
menambahkan tipe statis yang sound dari route sampai database, hot reload yang mempertahankan
state saat pengembangan, dan bundle native AOT yang mandiri saat produksi, tanpa runtime yang perlu
dipasang.

| Dimensi | Web dinamis (PHP / Laravel) | **Daravel (Dart AOT)** | Web sistem (Rust / Go) |
| :-- | :-- | :-- | :-- |
| **Sintaks dan ergonomi** | Ekspresif, ringkas, fitur lengkap | **API ekspresif bergaya Laravel, tanpa seremoni** | Lifetime dan trait bound (Rust) atau boilerplate berulang (Go) |
| **Keamanan tipe** | Dinamis; analisis statis bersifat opsional | **Tipe sound saat kompilasi dari route sampai kolom** | Tipe ketat saat kompilasi |
| **Siklus umpan balik** | Muat ulang tiap simpan, tanpa cek compiler | **Hot reload VM yang mempertahankan state; lint IDE langsung dengan plugin analyzer (1.28)** | Kompilasi ulang dan restart setiap ada perubahan |
| **Artefak deployment** | Source tree, runtime PHP, PHP-FPM atau Octane | **Satu bundle native AOT (sekitar 11 ms sampai respons pertama, sekitar 23 MB idle)** | Satu biner native |
| **Core dan state bersama** | Proses shared-nothing; lock dan limit disimpan di store luar (database secara bawaan, atau Redis) | **Worker isolate di satu port dengan coordinator bawaan ber-lease di satu server, `daravel_redis` lintas server; tanpa data race, tanpa borrow checker** | Memori bersama di satu node juga (`DashMap`, `Moka`), di balik `Arc`/`RwLock` dan `Send + Sync + 'static` |
| **SSE dan streaming AI** | Stream panjang menahan satu worker FPM | **Stream `async*` non-blocking; server MCP dengan `daravel_mcp` (1.28)** | Stream async native; MCP lewat SDK terpisah |
| **Berdampingan dengan Laravel** | Asli | **Paritas wire dan database yang terkunci (Sanctum, `$2y$`, `Crypt`, tabel queue)** | Ditulis ulang sendiri |

> **Status.** Daravel stabil sejak `1.0.0`; rilis saat ini adalah
> `<!-- release -->1.38.0<!-- /release -->`, dipublikasikan di
> [pub.dev](https://pub.dev/packages/daravel) oleh publisher terverifikasi
> `framework.daravel.dev`. Daravel tetap di `1.x`: rilis patch tidak pernah merusak kode,
> dan perubahan yang merusak API Dart hanya datang di rilis minor, dengan catatan upgrade dan
> `dart fix` bila perubahannya mekanis; format yang berhadapan dengan Laravel dikunci oleh
> suite konformansi.

## Mengapa Daravel?
<!-- sha256:50ac68414203 -->

<p align="center"><img src="docs/brand/svg/daravel-runtime.svg" alt="Graf node runtime Daravel. Client mencapai reverse proxy lewat HTTPS; proxy meneruskan HTTP ke port 8000, yang di-bind oleh setiap worker isolate dengan shared: true, sehingga sistem operasi memberikan setiap koneksi ke satu worker. Setiap worker menjalankan router, middleware, dan handler, memberi setiap request scope Zone untuk facade Auth, DB, Cache, dan Log serta DB.transaction, dan membuka koneksi database sendiri. Di main isolate, supervisor menjalankan, menjalankan ulang, menuntaskan, dan me-restart worker, dan coordinator menjaga rate limit fixed-window, nilai dan lock cache store process, denylist JWT, metrik gabungan, fan-out broadcast, dan anggota presence untuk semua worker. Redis atau database bersifat opsional, untuk beberapa server atau --processes." width="100%"></p>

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
   Pindahkan aplikasi [endpoint demi endpoint](docs/guide/id/migrating-from-laravel.md).
6. **Route yang mendokumentasikan dirinya sendiri.** `.validates(StoreUserRequest())`,
   `.rules({...})`, dan `.returns(UserResource.schema, shape: .paginated)` membuat kernel
   menjawab 403/422 sebelum handler berjalan, mengisi `request.validated()`, dan menjadi masukan
   `dartisan openapi:generate`, yang mengubah rule Laravel yang sama (`required|email|max:255`,
   `items.*.id`, `confirmed`) menjadi OpenAPI 3.1.
7. **Pengaman bawaan.** Hashing password (bcrypt, Argon2id, PBKDF2) berjalan di compute isolate,
   sehingga lonjakan login tidak memblokir event loop. `dartisan lint` menolak interpolasi string
   SQL, `dart:mirrors`, `print`, dan static yang bisa diubah di kode aplikasi, serta kelas yang
   tertinggal dari registry. Suite regresi keamanan dan suite konformansi berjalan di CI.

Diukur, bukan diklaim: [`bench/`](bench/README.md) mem-build server secara AOT dan melaporkan
setiap skenario relatif terhadap server `dart:io` polos di run yang sama. Angka di atas adalah
median dari tiga kali menjalankan workflow benchmark (31 Desember 2026, 1.36.2) di runner Linux
GitHub Actions dengan 4 CPU, tempat generator beban berbagi mesin yang sama. Di sana `GET /ping`
Daravel mencapai 105% throughput `dart:io` polos dengan satu isolate dan 113% dengan empat (tiap
run memberi 82% sampai 105% dan 97% sampai 129%), dan pada engine native 2,8 dan 2,0 kalinya.
[Halaman benchmark](docs/guide/id/benchmarks.md) menyandingkan kedua engine dengan Laravel, klasik
dan di Octane, Laravel Go, dan Laravel Rust, dengan database di jalurnya.

## Fitur
<!-- sha256:8a9098ac6595 -->

| Area | Yang tersedia saat ini |
| :-- | :-- |
| **Fondasi** | Service container dengan masa hidup singleton/scoped/transient, deferred provider, `.env` + `.env.{APP_ENV}`, section konfigurasi bertipe, validasi konfigurasi saat boot |
| **HTTP** | Pipeline middleware dengan alias, grup, dan prioritas; trusted proxy, CORS, header keamanan, batas body, request id, timeout per route, `defer()`, terminable middleware |
| **Routing** | Router radix, batasan, parameter opsional, grup, resource, route model binding, route bernama, signed URL |
| **Validasi** | ~50 rule dengan semantik keberadaan ala Laravel, wildcard (`items.*.id`), `FormRequest`, payload 422 Laravel 12, pesan `en`/`id` |
| **Database** | Query builder untuk grammar SQLite, PostgreSQL, dan MySQL; paginasi length-aware, sederhana, dan cursor; savepoint; retry; callback after-commit |
| **ORM** | Hybrid Active Record: cast, accessor/mutator, scope, soft delete, observer, eager loading, `HasOne/HasMany/BelongsTo/BelongsToMany/HasManyThrough` |
| **Skema** | Membuat dan mengubah tabel, foreign key, rebuild tabel SQLite, `migrate:fresh`, seeder, model factory dengan faker bawaan |
| **Auth** | Hashing Argon2id/bcrypt/PBKDF2 di luar event loop, `Crypt` AES-256, token yang kompatibel dengan Sanctum, JWT (HS256/EdDSA), multi-guard `auth:token,jwt`, Gate & Policy, middleware `can:` |
| **Konkurensi** | Supervisor + worker yang berbagi satu port, readiness barrier, respawn dengan deteksi crash berulang, coordinator di main isolate untuk state seluruh proses |
| **Cache & limit** | Store memory (LRU), process, file, dan database; `remember` dengan perlindungan stampede, `flexible`, atomic lock; rate limiter fixed-window ala Laravel (dibagi semua worker, dengan lease lokal adaptif) dan `throttle:` |
| **Realtime** | Laravel Echo lewat protokol Pusher seperti Laravel Reverb (channel publik, private, dan presence, whisper), `ShouldBroadcast`, broadcast lewat Reverb atau Pusher Channels, route SSE dan WebSocket |
| **Queue & jadwal** | Event dengan listener di queue, job dengan retry, backoff, timeout, unique job, dan middleware; driver sync/memory/database; scheduler cron dengan perlindungan tumpang tindih |
| **API & file** | `JsonResource` dengan atribut kondisional dan koleksi `data/links/meta` ala Laravel; disk local/public/memory dengan `Storage.fake()` |
| **Observabilitas** | Logging terstruktur berbasis channel dengan konteks request dan redaksi secret, Prometheus `/metrics` yang digabung dari semua worker, health probe `/up` dan `/up/ready` |
| **Testing** | `TestClient` dengan `actingAs` dan 30+ assertion fluent, `refreshDatabase` (migrasi sekali, rollback di setiap test), assertion database, fake `Event/Queue/Storage`, `Log.spy()`, time travel lewat `Clock` |
| **Kualitas** | `daravel_lints` (tanpa reflection, tanpa `print`, tanpa static yang bisa diubah di `lib/app`, tanpa interpolasi SQL, kelas yang belum terdaftar) dan pengecekan arsitektur untuk aplikasi maupun graf modul framework itu sendiri |
| **Konformansi Laravel** | Format wire dan penyimpanan Laravel 12 yang dikunci (error, paginasi, resource, token Sanctum, bcrypt, `Crypt`, tabel bersama), `parity.yaml` yang dicek mesin, dan matcher konformansi untuk test Anda sendiri |
| **Keamanan & performa** | Suite regresi keamanan (injection, spoofing, JWT, traversal, ReDoS, fuzzing, timing) dan harness benchmark dengan gerbang regresi setiap malam |

## Laravel ↔ Daravel sekilas
<!-- sha256:9a37183e558a -->

Daravel mempertahankan nama dan semantik Laravel dan hanya menyesuaikan sintaksnya dengan Dart.
Setiap sel Dart di bawah ini dikompilasi dan dijalankan oleh test suite, yang gagal bila sebuah sel
berbeda dari kode yang dijalankannya. Sel-sel ini menampilkan `main`: nama bertipe (`User.cols`,
`User.rels`, `createWith`, `Mw.*`, `postValidated` beserta input bertipenya) dan `daravel_mcp` baru
ada di 1.28.0. Nama kolom, path relasi, middleware `Mw.*`, dan field request diperiksa oleh
compiler: salah ketik tidak lolos kompilasi.
Nama yang tetap berupa string (`'roles'` pada `sync`, limiter `'posts'`) diperiksa saat dipakai.

<table>
<tr>
<th width="50%">Laravel (PHP)</th>
<th width="50%">Daravel (Dart)</th>
</tr>
<tr>
<td>

```php
// bootstrap/app.php
return Application::configure(basePath: dirname(__DIR__))
    ->withRouting(api: __DIR__.'/../routes/api.php', health: '/up')
    ->withMiddleware(fn (Middleware $m) => $m->append(RequestId::class))
    ->withSchedule(fn (Schedule $s) => $s->job(new PruneTokens)->daily())
    ->create();
```

</td>
<td>

```dart
// bootstrap/app.dart
Application createApp() =>
    Application.configure(basePath: '.')
        .withRouting(api: apiRoutes, health: '/up')
        .withMiddleware((m) => m.use(const [RequestIdMiddleware()]))
        .withSchedule((s) => s.job(const PruneTokens()).daily())
        .create();
```

</td>
</tr>
<tr>
<td>

```php
Route::post('/posts', [PostController::class, 'store'])
    ->middleware(['auth', 'throttle:posts']);

public function store(StorePostRequest $request)
{
    $post = Post::create($request->validated());

    return new PostResource($post); // 201 Created
}
```

</td>
<td>

```dart
router
    .postValidated('/posts', const StorePostRequest(), posts.store)
    .middleware([Mw.auth(), Mw.throttle('posts')])
    .returns(PostResource.schema, name: 'Post');

Future<Object?> store(Request request, StorePostInput data) async {
  final post = await Post.createWith(title: data.title, body: data.body);

  return PostResource(post); // 201 Created
}
```

</td>
</tr>
<tr>
<td>

```php
$users = User::with('posts.comments')
    ->withCount('posts')
    ->where('active', true)
    ->paginate();

$user->roles()->sync([2, 3]);
```

</td>
<td>

```dart
final users = await User.query()
    .with_([User.rels.posts.comments])
    .withCount(User.rels.posts)
    .where(User.cols.active.eq(true))
    .paginate();

await user.sync('roles', [2, 3]);
```

</td>
</tr>
<tr>
<td>

```php
DB::transaction(function () use ($data, $user) {
    $order = Order::create([
        'total' => $data['total'],
        'user_id' => $user->id,
    ]);

    // Dispatched after the outer commit.
    SendReceipt::dispatch($order->id)
        ->onQueue('emails')
        ->afterCommit();
});
```

</td>
<td>

```dart
await DB.transaction(() async {
  final order = await Order.createWith(total: data.total, userId: user.id);

  // Dispatched after the outer commit.
  await Queue.dispatch(SendReceipt(order.id)).onQueue('emails');
});
```

</td>
</tr>
<tr>
<td>

```php
class SendWelcomeEmail implements ShouldQueue
{
    use Queueable;

    public $tries = 3;
    public $backoff = [10, 60];

    public function __construct(public User $user) {}

    public function handle(): void
    {
        // ...
    }
}

SendWelcomeEmail::dispatch($user)->onQueue('emails');
```

</td>
<td>

```dart
final class SendWelcomeEmail extends Job {
  const SendWelcomeEmail(this.userId);

  final int userId;

  @override
  String get jobName => 'send-welcome-email';

  @override
  int get tries => 3;

  @override
  List<Duration> get backoff => [10.seconds, 60.seconds];

  @override
  Map<String, Object?> toJson() => {'user_id': userId};

  @override
  Future<void> handle(JobContext ctx) async {
    // ...
  }
}

await Queue.dispatch(SendWelcomeEmail(user.id)).onQueue('emails');
```

</td>
</tr>
<tr>
<td>

```php
$stats = Cache::remember('stats', 60, fn () => Stats::compute());

Cache::lock('report', 10)->block(5, fn () => Report::build());

Route::get('/search', [SearchController::class, 'index'])
    ->middleware('throttle:60,1');
```

</td>
<td>

```dart
final stats = await Cache.remember('stats', 60.seconds, Stats.compute);

await Cache.lock('report').block(5.seconds, Report.build);

router.get('/search', search.index).middleware([
  Mw.throttleLimit(maxAttempts: 60),
]);
```

</td>
</tr>
<tr>
<td>

```php
Queue::fake();

$this->actingAs($user)
    ->postJson('/api/posts', ['title' => 'Hello', 'body' => 'World'])
    ->assertCreated()
    ->assertJsonPath('data.title', 'Hello');

Queue::assertPushed(PublishPost::class);
```

</td>
<td>

```dart
final queue = Queue.fake();

(await client
        .actingAs(user)
        .post('/api/posts', json: {'title': 'Hello', 'body': 'World'}))
    .assertCreated()
    .assertJsonPath('data.title', 'Hello');

queue.assertPushed<PublishPost>();
```

</td>
</tr>
<tr>
<td>

```php
// laravel/mcp
#[Name('search_products')]
#[Description('Finds products by name.')]
#[IsReadOnly]
#[IsIdempotent]
class SearchProducts extends Tool
{
    public function schema(JsonSchema $schema): array
    {
        return [
            'query' => $schema->string()->required(),
            'in_stock' => $schema->boolean(),
        ];
    }

    public function handle(Request $request): ResponseFactory
    {
        $input = $request->validate([
            'query' => 'required|string|max:100',
            'in_stock' => 'boolean',
        ]);

        $products = Product::query()
            ->whereLike('name', "%{$input['query']}%")
            ->when(
                $input['in_stock'] ?? false,
                fn ($query) => $query->where('stock', '>', 0),
            )
            ->get(['sku', 'name']);

        return Response::structured([
            'products' => $products->toArray(),
        ]);
    }
}
```

</td>
<td>

```dart
final class SearchProducts extends McpServerTool {
  @override
  String get name => 'search_products';

  @override
  String get description => 'Finds products by name.';

  @override
  Map<String, Object> get rules => {
    'query': Rules.required().string().max(100),
    'in_stock': Rules.boolean(),
  };

  @override
  McpToolAnnotations get annotations =>
      const McpToolAnnotations(readOnlyHint: true, idempotentHint: true);

  @override
  Object? handle(ValidatedData input, McpContext context) {
    final query = input.string('query').toLowerCase();
    final inStock = input.maybeBoolean('in_stock') ?? false;
    return {
      'products': [
        for (final p in _products)
          if (p.name.toLowerCase().contains(query) && (!inStock || p.stock > 0))
            {'sku': p.sku, 'name': p.name},
      ],
    };
  }
}
```

</td>
</tr>
</table>

## Mulai cepat
<!-- sha256:06bce1c7b78a -->

Membutuhkan [Dart SDK](https://dart.dev/get-dart) `^3.14` (Flutter 3.50+). SQLite sistem tidak
diperlukan: `package:sqlite3` mengunduh build SQLite yang hash-nya diverifikasi lewat build hook
dan menyertakannya bersama aplikasi (set `hooks: user_defines: sqlite3: source: system` di
`pubspec.yaml` untuk memakai library sistem operasi).

Buat aplikasi dengan CLI dari pub.dev:

```bash
dart pub global activate dartisan_cli
dartisan new blog                             # template api; --template=minimal untuk yang lebih ringkas
cd blog
dart run bin/dartisan.dart migrate --seed
dart run bin/dartisan.dart serve --watch
```

Atau kerjakan framework-nya sendiri dan jalankan aplikasi starter dari clone:

```bash
git clone https://github.com/daravel-dev/daravel.git
cd daravel
dart pub get                                  # me-resolve seluruh workspace

cd apps/daravel_starter
cp .env.example .env
dart run bin/dartisan.dart key:generate       # menulis APP_KEY ke .env
dart run bin/dartisan.dart migrate --seed     # tabel users, tokens, cache, dan jobs
dart run bin/dartisan.dart serve --watch      # http://127.0.0.1:8000 dengan hot reload
```

```bash
curl http://127.0.0.1:8000/up                 # liveness
curl http://127.0.0.1:8000/up/ready           # {"status":"ok","checks":{"database":…,"cache":…}}
curl -X POST http://127.0.0.1:8000/api/auth/register \
     -H 'content-type: application/json' \
     -d '{"name":"Ana","email":"ana@example.com","password":"secret-123","password_confirmation":"secret-123"}'
```

Atau mulai aplikasi baru dari clone. Bila dijalankan dari clone, `dartisan new` berhenti dan
menyebutkan dari mana framework bisa diambil, karena template clone bisa memakai API yang belum
ada di pub.dev: `--path-deps` bergantung pada paket clone ini, `--path` pada checkout lain,
`--source=git` pada repository ini lewat git, dan `--source=pub` pada pub.dev:

```bash
dart run packages/dartisan_cli/bin/dartisan.dart new ../blog --path-deps
cd ../blog
dart run bin/dartisan.dart migrate --seed
dart run bin/dartisan.dart serve --watch
```

Layani di semua core dan proses pekerjaan latar belakang:

```bash
dart run bin/dartisan.dart serve --isolates=4           # supervisor + 4 worker di satu port
dart run bin/dartisan.dart queue:work --queue=emails,default
dart run bin/dartisan.dart schedule:work
```

Kirim sebagai bundle native (`bin/server` ditambah SQLite yang disertakan di `lib/`; deploy
direktorinya):

```bash
dart run bin/dartisan.dart build                   # = dart build cli -t bin/server.dart -o build/server
APP_ISOLATES=4 METRICS_ENABLED=true ./build/server/bundle/bin/server
dart run tool/smoke.dart                           # mem-boot bundle dan mengujinya
dart run bin/dartisan.dart build --docker          # Dockerfile multi-stage, tanpa libsqlite3
```

## Struktur proyek
<!-- sha256:fadde553e1d6 -->

Aplikasi starter mengikuti tata letak Laravel 12, jadi developer Laravel tidak akan tersesat:

```text
apps/daravel_starter/
├── bin/
│   ├── server.dart              # entrypoint HTTP (dikompilasi menjadi bundle native)
│   └── dartisan.dart            # CLI milik proyek
├── bootstrap/
│   ├── app.dart                 # Application.configure(...): routing, auth, event, jadwal
│   ├── migrations.dart          # registry eksplisit yang dirawat `dartisan make:*`
│   ├── seeders.dart
│   ├── jobs.dart
│   ├── policies.dart            # registerPolicies(gate)
│   ├── listeners.dart           # registerListeners(events)
│   └── commands.dart            # command dartisan buatan sendiri
├── routes/
│   ├── api.dart                 # di-mount di bawah /api
│   ├── web.dart
│   └── console.dart             # task terjadwal
├── lib/app/
│   ├── console/commands/        # command dartisan buatan sendiri
│   ├── events/                  # kelas event biasa
│   ├── http/controllers/        # controller adalah kelas biasa; handler berupa tear-off method
│   ├── http/requests/           # FormRequest
│   ├── http/resources/          # JsonResource
│   ├── jobs/                    # job di queue
│   ├── listeners/               # listener event
│   ├── models/                  # model Hybrid Active Record
│   └── policies/                # policy otorisasi
├── database/
│   ├── migrations/              # m_<timestamp>_<name>.dart
│   ├── factories/
│   └── seeders/
├── test/
│   ├── feature/                 # test TestClient dan refreshDatabase (SQLite in-memory)
│   └── architecture_test.dart   # lint, kelengkapan registry, aturan import
└── tool/smoke.dart              # smoke test bundle AOT yang dipakai CI
```

Monorepo ini adalah pub workspace Dart:

| Paket | Kegunaan |
| :-- | :-- |
| [`packages/daravel`](packages/daravel) | Inti framework |
| [`packages/daravel_test`](packages/daravel_test) | Toolkit testing: `TestClient`, assertion, `refreshDatabase`, time travel, helper arsitektur |
| [`packages/daravel_lints`](packages/daravel_lints) | Rule lint berbasis AST dan pengecekan registry, dijalankan oleh `dartisan lint` dan di test |
| [`packages/daravel_lints_plugin`](packages/daravel_lints_plugin) | Rule `daravel_lints` di editor dan di `dart analyze`, sebagai plugin analysis server |
| [`packages/dartisan_cli`](packages/dartisan_cli) | Command-line interface `dartisan` dan generator kode |
| [`packages/daravel_mysql`](packages/daravel_mysql) | Driver MySQL dan MariaDB |
| [`packages/daravel_permission`](packages/daravel_permission) | Role dan permission pada tabel spatie/laravel-permission |
| [`packages/daravel_session`](packages/daravel_session) | Session yang kompatibel dengan Laravel (file atau tabel `sessions`), cookie terenkripsi, dan proteksi CSRF |
| [`packages/daravel_activitylog`](packages/daravel_activitylog) | Riwayat perubahan model dan activity log pada tabel spatie/laravel-activitylog |
| [`packages/daravel_excel`](packages/daravel_excel) | Ekspor dan impor Excel dan CSV dengan concern Laravel Excel, di-stream dengan memori konstan |
| [`packages/daravel_log_viewer`](packages/daravel_log_viewer) | Halaman log viewer: file dibaca dari ujungnya, filter, live tail, data rahasia disensor |
| [`packages/daravel_pulse`](packages/daravel_pulse) | Dashboard seperti Laravel Pulse: request, request dan query lambat, exception, queue, dari semua isolate |
| [`packages/daravel_reverb`](packages/daravel_reverb) | Server Pusher dalam proses tersendiri seperti Laravel Reverb: `reverb:start`, beberapa aplikasi, restart tersebar, statistik per isolate |
| [`packages/daravel_reverb_client`](packages/daravel_reverb_client) | Klien Pusher seperti Laravel Echo untuk Dart dan Flutter (VM, mobile, desktop, web), untuk Laravel Reverb dan Daravel |
| [`packages/daravel_payments`](packages/daravel_payments) | Midtrans, Xendit, dan Stripe di balik satu API; webhook diverifikasi, diterapkan sekali, jumlah dicek |
| [`packages/daravel_medialibrary`](packages/daravel_medialibrary) | File dan gambar yang dilekatkan ke model di tabel media spatie/laravel-medialibrary, konversi murni Dart |
| [`packages/daravel_teorion`](packages/daravel_teorion) | Query filter dari request, format laravel-teorion |
| [`packages/daravel_livekit`](packages/daravel_livekit) | SDK server LiveKit: access token, room, webhook terverifikasi |
| [`packages/daravel_google`](packages/daravel_google) | Google: token OAuth dengan refresh, service account, event Calendar dengan link Meet |
| [`packages/daravel_teobiefy`](packages/daravel_teobiefy) | Payload API terenkripsi yang kompatibel dengan protokol teobiefy v1 di Laravel |
| [`packages/daravel_s3`](packages/daravel_s3) | Disk penyimpanan S3, Cloudflare R2, dan MinIO: SigV4 Dart murni, streaming multipart, presigned URL |
| [`packages/daravel_scout`](packages/daravel_scout) | Laravel Scout di database: `LIKE`, full text, serta pencarian semantik dan hybrid di pgvector atau MariaDB |
| [`packages/daravel_mcp`](packages/daravel_mcp) | Server Model Context Protocol (`laravel/mcp`): tool yang divalidasi dengan rule, resource, template, dan prompt lewat Streamable HTTP dan stdio |
| [`packages/daravel_redis`](packages/daravel_redis) | Redis dan Valkey untuk beberapa server: cache, lock, rate limit, queue, broadcasting |
| [`packages/daravel_sqlite`](packages/daravel_sqlite) | Paket driver SQLite (`db:install sqlite`) |
| [`packages/daravel_postgres`](packages/daravel_postgres) | Paket driver PostgreSQL (`db:install pgsql`) |
| [`packages/daravel_native`](packages/daravel_native) | Eksperimental: engine HTTP native (`DARAVEL_ENGINE=native`), untuk dipakai di belakang reverse proxy, tanpa WebSocket bila berjalan di `relic_native`; `dart:io` tetap menjadi bawaan |
| [`apps/daravel_starter`](apps/daravel_starter) | Aplikasi referensi dan test end-to-end |
| [`apps/virtual_classroom`](apps/virtual_classroom) | Aplikasi contoh: jadwal pelajaran di room LiveKit, undangan Google Calendar, role, query filter, activity log |
| [`apps/websocket_demo`](apps/websocket_demo) | Aplikasi contoh: chat dengan room lewat WebSocket dan `Broadcast`, socket echo, serta endpoint HTTP yang mendorong pesan ke socket |
| [`apps/cat_exam_demo`](apps/cat_exam_demo) | Aplikasi contoh: ujian berbasis komputer dengan kunci perangkat per peserta, jawaban tersimpan otomatis, timer di server, skor dan peringkat seketika, dalam bahasa Inggris dan Indonesia |
| [`apps/mcp_demo`](apps/mcp_demo) | Aplikasi contoh: server MCP pengetahuan publik yang stateless dan server workspace yang dilindungi token, dengan tool tervalidasi, policy, transaksi, progres, resource, dan prompt |

Paket yang diterbitkan di pub.dev ([`daravel`](https://pub.dev/packages/daravel),
[`dartisan_cli`](https://pub.dev/packages/dartisan_cli),
[`daravel_test`](https://pub.dev/packages/daravel_test),
[`daravel_lints`](https://pub.dev/packages/daravel_lints),
[`daravel_lints_plugin`](https://pub.dev/packages/daravel_lints_plugin),
[`daravel_mysql`](https://pub.dev/packages/daravel_mysql),
[`daravel_permission`](https://pub.dev/packages/daravel_permission),
[`daravel_session`](https://pub.dev/packages/daravel_session),
[`daravel_activitylog`](https://pub.dev/packages/daravel_activitylog),
[`daravel_excel`](https://pub.dev/packages/daravel_excel),
[`daravel_log_viewer`](https://pub.dev/packages/daravel_log_viewer),
[`daravel_pulse`](https://pub.dev/packages/daravel_pulse),
[`daravel_payments`](https://pub.dev/packages/daravel_payments),
[`daravel_medialibrary`](https://pub.dev/packages/daravel_medialibrary),
[`daravel_redis`](https://pub.dev/packages/daravel_redis),
[`daravel_teorion`](https://pub.dev/packages/daravel_teorion),
[`daravel_livekit`](https://pub.dev/packages/daravel_livekit),
[`daravel_google`](https://pub.dev/packages/daravel_google),
[`daravel_teobiefy`](https://pub.dev/packages/daravel_teobiefy),
[`daravel_s3`](https://pub.dev/packages/daravel_s3),
[`daravel_scout`](https://pub.dev/packages/daravel_scout),
[`daravel_mcp`](https://pub.dev/packages/daravel_mcp),
[`daravel_horizon`](https://pub.dev/packages/daravel_horizon),
[`daravel_reverb`](https://pub.dev/packages/daravel_reverb),
[`daravel_reverb_client`](https://pub.dev/packages/daravel_reverb_client),
[`daravel_sqlite`](https://pub.dev/packages/daravel_sqlite),
[`daravel_postgres`](https://pub.dev/packages/daravel_postgres)) dirilis bersama dengan satu
versi oleh publisher terverifikasi
[`framework.daravel.dev`](https://pub.dev/publishers/framework.daravel.dev); hanya paket
dari publisher itu yang merupakan bagian dari proyek ini. pub.dev juga menandainya kompatibel
dengan Flutter karena paketnya Dart murni, tetapi Daravel adalah framework server untuk Linux,
macOS, dan Windows; `daravel_reverb_client` satu-satunya paket yang juga ditujukan untuk aplikasi
Flutter.

## CLI dartisan
<!-- sha256:710d536c978f -->

Di terminal, `dartisan` dibuka dengan banner singkat dan command yang
dikelompokkan seperti `php artisan list` (teks usage polos saat di-pipe atau
di CI; `--no-color` atau `NO_COLOR` untuk tanpa warna):

```text
 _| _. ._|_ o _  _. ._
(_|(_|| |_ |_> (_|| |   Daravel <version> · Dart <sdk> · <os>
                        Made with the help of our sponsors ♥ github.com/sponsors/daravel-dev
```

| Kelompok | Command |
| :-- | :-- |
| Proyek | `new <name> [--template=api\|minimal] [--path] [--git]`, `about`, `doctor [--production]`, `key:generate [--show] [--force]`, `stub:publish`, `env:encrypt`, `env:decrypt`, `env:obfuscate`, `adopt <laravel-path> [--check]`, `down [--secret] [--retry]`, `up`, `tinker "<expr>"` |
| Serve & build | `serve [--host] [--port] [--isolates] [--watch] [--embed-queue] [--embed-scheduler]`, `build [--output] [--with-cli] [--docker] [--no-sqlite]`, `test [--conformance] [--security] [--coverage]`, `route:list [--path] [--method] [--name] [--json]`, `openapi:generate`, `lint [--json]`, `mcp:serve [--allow-write]`, `mcp:install`, `coordinator:stats` |
| Database | `migrate [--seed]`, `migrate:status`, `migrate:rollback [--step]`, `migrate:reset`, `migrate:fresh [--seed] [--force]`, `db:seed [--class] [--all]`, `model:sync [Model] [--dry-run]`, `model:show <Model> [--json]`, `db:show`, `db:table <table> [--limit]` |
| Generator | `make:model [-m -f -s -c -p -r --api --all]`, `make:migration`, `make:seeder`, `make:factory`, `make:controller [--api --resource --model]`, `make:request`, `make:middleware`, `make:job`, `make:policy`, `make:event`, `make:listener [--event]`, `make:resource`, `make:rule`, `make:observer`, `make:provider`, `make:command`, `make:test [--unit]` |
| Queue | `queue:work [--queue --tries --backoff --timeout --max-jobs --once --force]`, `queue:failed`, `queue:retry`, `queue:forget`, `queue:flush`, `queue:clear`, `queue:restart` |
| Jadwal | `schedule:run`, `schedule:work`, `schedule:list` |
| Cache & file | `cache:clear [store]`, `storage:link`, `static:hash` |

Generator memperbarui registry di `bootstrap/` (migrasi, seeder, job, policy, listener, dan
command buatan sendiri) melalui region yang ditandai, sehingga kelas baru langsung terhubung saat
dibuat. Setiap template bisa diubah setelah `stub:publish`:

```bash
dart run bin/dartisan.dart make:model Post --all --api
```

```text
created lib/app/models/post.dart
created database/migrations/m_2026_10_24_090507_create_posts_table.dart
updated bootstrap/migrations.dart
created database/factories/post_factory.dart
created database/seeders/post_seeder.dart
updated bootstrap/seeders.dart
created lib/app/http/controllers/post_controller.dart
created lib/app/policies/post_policy.dart
updated bootstrap/policies.dart
created lib/app/http/resources/post_resource.dart
```

## Arsitektur singkat
<!-- sha256:db37b615d7a5 -->

- **Container + scope Zone.** `Container.runScoped('request', …)` menyimpan scope di `Zone`
  anak; facade me-resolve container milik zone lebih dulu dan jatuh ke root per isolate, sehingga
  `DB`, `Auth`, `Cache`, dan `Log` bekerja sama baiknya di request, job, command, dan test.
- **Siklus hidup request.** Middleware global → routing radix-tree → route model binding →
  middleware route → handler → konversi respons otomatis, lalu fase terminate setelah respons
  ditulis. `404`, `405` (dengan `Allow`), `HEAD`, dan `OPTIONS` berperilaku persis seperti Laravel.
- **Scope state ([Arsitektur](docs/guide/id/architecture.md#konkurensi)).** Setiap store mendeklarasikan scope `isolate`, `process`, atau
  `cluster`. Rate limit default-nya `process` dan dilayani coordinator di main isolate, sehingga
  `throttle:60,1` berarti 60 per menit untuk seluruh server, bukan 60 per worker. Lock dan nilai
  cache mengikuti cache store-nya: milik tiap worker di store `memory` bawaan, milik server di
  `process`, milik semua server di `database` atau Redis.
- **Transaksi yang sadar zone.** `DB.transaction(() async { … })` menaruh executor transaksi di
  zone. Job di queue dan event `dispatchAfterCommit` menunggu commit dan dibuang saat rollback,
  termasuk savepoint bersarang.
- **Aman secara default.** Hanya SQL berparameter, hashing di compute isolate, perbandingan secret
  dengan waktu konstan, verifikasi hash yang tahan downgrade, redaksi log, dan IP client yang
  memperhitungkan trusted proxy.

## Roadmap
<!-- sha256:e57c14e85dd8 -->

| Tahap | Cakupan | Status |
| :-- | :-- | :-- |
| **0 & 1** | Fondasi inti, pengerasan HTTP, router radix, validasi, query builder & ORM SQLite/PostgreSQL/MySQL, migrasi/factory, auth Sanctum/JWT/Gate, supervisor multi-isolate & coordinator, event/queue/scheduler, OpenAPI 3.1, generator CLI, suite konformansi & keamanan → **1.0.0** | ✅ selesai |
| **1.x** | Lokalisasi, feature flag, SSE & WebSocket, `client:flutter`, `dartisan mcp:serve`, `adopt` & `route:diff`, replikasi WAL SQLite, Redis/Valkey, S3, session/CSRF, Scout (full-text search), Pulse, Log Viewer, Permission, Activity Log, Media Library, Excel, Payments, LiveKit, Google, Teorion, Teobiefy; terbaru **<!-- release -->1.38.0<!-- /release -->** | ✅ selesai |
| **1.28** | Dirilis di `1.28.0`: kolom, relasi, dan request bertipe (`Model.cols`, `Model.rels`, `createWith`, `FormRequest<T>` dan `request:sync`, `Mw.*`, `Routes.*` dan `names:sync`), vector rerank SIMD di Scout, `daravel_mcp` (server `laravel/mcp` lewat Streamable HTTP & stdio), `daravel_horizon` (supervisor queue berbasis isolate & dashboard), `daravel_reverb` & `daravel_reverb_client` (server Pusher mandiri & client Echo Dart/Flutter), `daravel_lints_plugin` (plugin analyzer IDE langsung) | ✅ selesai |
| **1.29** | Dirilis di `1.29.0`: load shedding aktif secara default di produksi dan `HTTP_MAX_CONCURRENCY`, graceful shutdown yang menunggu request yang sedang berjalan, group middleware `api` yang terdaftar di setiap route API dan group `web` di setiap route web kecuali ada route web yang sudah menjalankan salah satu middleware-nya, mode maintenance di cache store bersama, W3C Trace Context, upload langsung ke S3 dan temporary URL di media library, client MySQL dan MariaDB disertakan di dalam `daravel_mysql`, Zstandard di `daravel_teobiefy`, EdDSA lewat `libcrypto` sistem di Linux, dan JSON yang ditulis langsung sebagai byte UTF-8 (`paginateJson`, `streamJson`) | ✅ selesai |
| **1.30** | Dirilis di `1.30.0`: satu isolate HTTP untuk setiap prosesor secara default (paling banyak 8; satu dengan SQLite) dan cache yang dipakai bersama, `SIGHUP` untuk memindahkan server multi-proses ke rilis baru, tamu di route `auth` dikirim ke halaman login, halaman error yang memuat kode sumber saat `APP_DEBUG` aktif, limit di eager load per parent, ES256 untuk JWT, `TRUSTED_PROXIES`, jadwal setiap beberapa detik, upload file dan download streaming di HTTP client, `dartisan route:explain`, `schema:diff`, dan `doctor --live`, role per tim di `daravel_permission`, workbook `.xls` dan gaya sel di `daravel_excel`, dan data Pulse semua server di satu database | ✅ selesai |
| **1.31** | Dirilis di `1.31.0`: route `idempotent()` yang menjawab `Idempotency-Key` berulang tanpa berjalan dua kali, `JwksVerifier` untuk token Firebase, Google, dan penerbit lain, lock di sekitar `migrate`, `HTTP_CANCEL_ON_TIMEOUT=enforce`, `Http.breaker`, `dartisan check` dan `api:breaking`, `ServiceProvider.shutdown()`, peringatan saat mendekati batas memori, `Storm` dan `TestRedis` di `daravel_test`, update dan delete yang mematuhi limit, offset, dan join, policy baru yang menolak sampai aturannya ditulis, dan `daravel_native`, mesin HTTP native eksperimental | ✅ selesai |
| **1.32** | Dirilis di `1.32.0`: `withSession(authenticateSessions: true)` dan `guard.logoutOtherDevices(password)`, pembayaran yang dicatat sebelum gateway ditanya dan `dartisan payment:check --starting`, `DB.afterCommit`, `??` untuk operator `jsonb` PostgreSQL di SQL mentah, relasi `latestOfMany` yang memuat satu baris di setiap query, `validated()` yang memberi apa yang disebut rule, migrasi yang tidak ikut dijalankan oleh rilis kedua, server `APP_PROCESSES` yang berhenti saat tidak satu pun prosesnya kembali mendengarkan, dan pemakaian CPU yang lebih kecil untuk setiap query di MySQL dan MariaDB | ✅ selesai |
| **1.33** | Dirilis di `1.33.0`: pemakaian CPU yang lebih kecil untuk setiap request dan untuk database, client PostgreSQL milik Daravel sendiri (`DB_PGSQL_CLIENT`, `DB_REQUIRE_AUTH`), pembacaan singkat yang berbagi koneksi (`DB_PGSQL_SHARED_READS`, `DB_MYSQL_SHARED_READS`), `DB_SOCKET` untuk MySQL dan MariaDB, singleton yang tidak mengambil apa pun milik satu request (`ScopeRequiredException`, ditemukan oleh `dartisan doctor`), `503` dengan `Retry-After` selama database mati, `UnknownCommitException`, transaksi di dua koneksi, presence channel yang bertahan saat sebuah server mati, dan core native eksperimental milik Daravel sendiri di `daravel_native` | ✅ selesai |
| **1.34** | Dirilis di `1.34.0`: `DB.transaction` yang dibatalkan atau diakhiri oleh SQL-nya sendiri tidak dianggap berhasil, satu baris setiap kali berhenti yang mempertanggungjawabkan setiap koneksi, statement tersimpan yang disiapkan ulang setelah semenit, satu rencana untuk penulisan biasa di PostgreSQL, error PgBouncer yang dibedakan dari error server, penghentian yang menunggu jawaban yang masih ditulis, dan penerimaan koneksi baru yang sampai sekitar dua kali lebih cepat di `dart:io` | ✅ selesai |
| **1.35** | Dirilis di `1.35.0`: path, `Accept`, parameter yang mengambil beberapa segmen, resource, event model, dan rule validasi seperti di Laravel, `TINYINT(1)` dan `BIT` di MySQL yang terbaca sebagai angka, kolom `UUID` di MariaDB, koneksi ke database dan Redis yang diawasi sistem operasi, `db:transfer` menurut seluruh primary key dan sampai digit terakhir, presence channel yang membandingkan anggotanya (`REVERB_SCALING_RECONCILE`), semua frekuensi scheduler Laravel, gambar di dalam mail (`embed`), nama channel log milik Laravel, dan MCP 2026-07-28 di `daravel_mcp` | ✅ selesai |
| **1.36** | Dirilis di `1.36.0`: swap ke rilis baru untuk server satu proses (`SERVER_SWAP`), `bin/server serve:swap` yang exit code-nya memberi tahu skrip deploy rilis mana yang melayani, exit code untuk penghentian yang memutus pekerjaan (`SHUTDOWN_REPORT_FORCED`), `Cast.encrypted` dan `Cast.encryptedJson`, policy yang menjawab 404 (`AuthResponse.denyAsNotFound`), `uniqueIds` untuk UUID dan ULID di samping key, query model sebagai subquery, `useCurrentOnUpdate()`, `charset()`, dan `collation()` di migration, closure `async` di dalam query yang ditolak, tanggal bersistem 1904 di impor Excel, dan memori unggahan besar yang dikembalikan ke sistem | ✅ selesai |
| **1.37** | Dirilis di `1.37.0`: `dartisan profile` yang merinci waktu yang dipakai satu route, `HTTP_SEND_TIMEOUT` untuk client yang berhenti membaca jawabannya, `schema:diff` yang membandingkan key, index, dan foreign key, middleware dalam urutan `$middlewarePriority` Laravel, `migrate:rollback --step` yang menghitung migration, `truncate()` di PostgreSQL tanpa `CASCADE`, job dan task terjadwal di kartu query storm Pulse, metrik worker embedded di `/metrics`, lebih sedikit instruksi untuk sebuah request di engine native, dan perbaikan di queue, transaksi, migration, sesi, file, pembayaran, dan paket tambahan | ✅ selesai |
| **1.38** | Dirilis di `1.38.0`: kerja untuk sebuah request 5 sampai 56 % lebih sedikit, worker yang tetap mematuhi `HTTP_MAX_QUEUE_DELAY` saat diserbu request dan menjawab health check dalam hitungan milidetik, queue worker yang menunggu selama database atau Redis hilang, `dartisan down` juga untuk worker dan scheduler (`queue:work --force`, `evenInMaintenanceMode()`), store, mailer, dan pengaturan yang tidak mungkin benar disebut saat server mulai, server kedua di samping yang pertama ditolak, `Schema.drop` di PostgreSQL tanpa `CASCADE`, `db:transfer` yang membaca sumbernya seperti pada satu saat, versi 0.2.0 dari inti native, dan perbaikan di queue, validasi, pengaturan, cadangan, gzip, broadcasting, dan paket tambahan | ✅ selesai |
| **DX & Tooling** | Codegen `part` bebas boilerplate (`*.daravel.dart`) agar file model/request tetap bersih, *primary constructors* di stub, migrasi otomatis `fix_data.yaml`, serta `dartisan` & launcher MCP ber-cache yang menyala di bawah satu detik | direncanakan |
| **Runtime & Ekosistem** | Client `Http` keluar v2 berbasis stream (stream, multipart & rantai `CancellationToken` ujung-ke-ujung untuk proxy AI/LLM), `daravel_otel` (OpenTelemetry `traceparent`), `daravel_socialite`, `daravel_telescope`, dan pemisahan driver micro-kernel murni (rilis minor `1.x` mendatang) | direncanakan |

## Dokumentasi
<!-- sha256:85fd2875ff4d -->

Panduan ada di [`docs/guide/id`](docs/guide/id/index.md) dalam Bahasa Indonesia, dan di
[`docs/guide`](docs/guide/index.md) dalam bahasa Inggris: memulai, routing, validasi, database,
respons, auth, pekerjaan latar belakang, mail dan notifikasi, testing, deployment (Docker, Cloud
Run, VPS), koeksistensi dengan Laravel, [migrasi dari Laravel](docs/guide/id/migrating-from-laravel.md),
keamanan, performa, dan [tabel paritas Laravel ⇄ Daravel](docs/guide/parity.md) yang dihasilkan
otomatis. `dart run tool/docs/generate.dart` mem-build situs HTML ke `build/site`. Catatan rilis
ada di [CHANGELOG.md](CHANGELOG.md).

## Proses desain
<!-- sha256:d12ff28f0e78 -->

Desain didokumentasikan sebelum dibangun. Arsitektur, spesifikasi modul, dan rencana per
slice ada di blueprint maintainer, dengan keputusan
dicatat sebagai ADR yang mengikat. Komentar kode merujuknya sebagai `BLUEPRINT_V2 §…` dan
`ADR-…`. Keputusan desain disimpan di catatan desain maintainer, yang tidak publik. Apa yang bisa
diamati aplikasi dari keputusan itu (state scope, supervisor beserta worker-nya, default untuk
koeksistensi dengan Laravel, perbedaan yang disengaja dari Laravel) ada di
[panduan](docs/guide/id/index.md).

## Brand
<!-- sha256:015158a61887 -->

<img src="docs/brand/svg/daravel-icon.svg" alt="Daravel icon" width="72" align="right">

Logo Daravel adalah simpul tak hingga: lengkung biru untuk Dart dan lengkung merah untuk
warisan Laravel, untuk aplikasi yang berjalan di keduanya berdampingan dan bisa bermigrasi ke
dua arah, dibingkai ornamen emas. Ikon dari 16 sampai 1024 px, logo transparan, versi satu
warna, lockup terang dan gelap, social preview, dan `favicon.ico` ada di
[`docs/brand`](docs/brand), bersama aturan pemakaiannya. Setiap file dihasilkan oleh
`tool/brand/generate.dart` (`dart run tool/brand/generate.dart`) dari ilustrasi di
`docs/brand/source`, yang menjadi sumber kebenaran.

## Gerbang kualitas
<!-- sha256:95546e579001 -->

Setiap commit dijalankan di Linux, Windows, dan macOS: `dart format --set-exit-if-changed`,
`dart analyze --fatal-infos` dengan strict casts, inference, dan raw types, `dart test` untuk
setiap paket (termasuk suite konformansi Laravel, suite keamanan, dan pengecekan `parity.yaml`),
pengecekan kemutakhiran dokumentasi dan terjemahannya, `dart build cli` untuk starter, dan smoke
test terhadap bundle yang dihasilkan. Benchmark dijalankan setiap malam (`bench/`).

```bash
dart format --output=none --set-exit-if-changed .
dart analyze --fatal-infos
(cd packages/daravel && dart test)
(cd packages/daravel_lints && dart test)
(cd packages/daravel_test && dart test)
(cd packages/dartisan_cli && dart test)
(cd apps/daravel_starter && dart test)
(cd packages/daravel && dart test --tags conformance)   # hanya kontrak Laravel
(cd packages/daravel && dart test --tags security)      # hanya suite keamanan
dart run tool/docs/generate.dart --check
```

## Mendukung & Mensponsori Daravel
<!-- sha256:e594b1eb75ff -->

Dukung pengembangan berkelanjutan Daravel melalui GitHub Sponsors:

- [💖 Sponsor @daravel-dev](https://github.com/sponsors/daravel-dev)

## Berkontribusi
<!-- sha256:4500388a04ba -->

Daravel terbuka untuk diskusi desain sama halnya dengan kode. Buka issue untuk mengusulkan
perubahan desain, atau pull request yang menjaga semua gerbang kualitas tetap hijau. Commit
memakai sign-off DCO. Lihat [CONTRIBUTING.md](CONTRIBUTING.md).

## Kerentanan keamanan
<!-- sha256:e7f58b0cf8ca -->

Bila Anda menemukan kerentanan keamanan, laporkan secara privat seperti dijelaskan di
[SECURITY.md](SECURITY.md), bukan dengan membuka issue publik.

## Lisensi & merek dagang
<!-- sha256:958b742130a0 -->

Daravel adalah perangkat lunak open-source berlisensi [MIT](LICENSE). Kode yang dihasilkan
`dartisan` (`new`, `make:*`, `model:sync`, `request:sync`, `names:sync`, `client:flutter`) di
proyek Anda sepenuhnya milik Anda,
tanpa batasan lisensi tambahan.
Teks dan logika yang mengikuti Laravel dan Spatie, client wire MySQL yang
disertakan `daravel_mysql` dari mysql_dart dan zim32/mysql.dart, beserta
lisensi MIT dan BSD-nya, dicantumkan di
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

**Penafian merek dagang:** "Laravel" adalah merek dagang Laravel Holdings Inc. "Dart" dan
"Flutter" adalah merek dagang Google LLC. Daravel adalah proyek open-source independen dan tidak
berafiliasi dengan, didukung oleh, atau disponsori oleh Laravel Holdings Inc. maupun Google LLC.
Laravel disebut hanya untuk menjelaskan inspirasi desain dan interoperabilitas (nominative fair
use).
