<!-- source: routing.md sha256:53ef17c4fd87 -->
# Routing

Route didaftarkan di `routes/api.dart` (di-mount di bawah `/api`) dan
`routes/web.dart`. Handler menerima `Request` dan mengembalikan sebuah nilai:
`Response`, resource, model, map atau list (JSON), string (teks), atau
`null` (204).

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#routing -->
```dart
void apiRoutes(Router router) {
  router
      .get('/posts', (request) async {
        final page = await Post.query().scope('published').latest().paginate();
        return JsonResource.collection(page, PostResource.new);
      })
      .name('posts.index');

  router
      .get('/posts/{id}', (request) async {
        final post = await Post.query().findOrFail(request.param<int>('id'));
        return PostResource(post);
      })
      .name('posts.show')
      .whereNumber('id');

  router.group((router) {
    router
        .post('/posts', (request) async {
          final data = request.validated();
          final post = await Post.query().create(data.toMap());
          return PostResource(post).withStatus(201);
        })
        .name('posts.store')
        .validates(const StorePostRequest())
        .returns(PostResource.schema, name: 'Post');
  }, middleware: const ['auth', 'throttle:writes']);
}
```
<!-- /include -->

### Route di luar `/api`

Route `api:` dipasang di bawah `apiPrefix` (`/api`). Aplikasi yang API-nya
berada di tempat lain, atau di beberapa root, memasangnya sendiri dengan
`then:`:

```dart
.withRouting(
  web: webRoutes,
  apiPrefix: '',                        // atau jangan isi api:
  then: [
    (router) => router.group(adminV1, prefix: '/admin/v1'),
    (router) => router.group(adminV2, prefix: '/admin/v2'),
    (router) => router.group(mobile, prefix: '/{tenant}/v2'),
  ],
)
```

`Request.current` memberikan request yang sedang ditangani di mana pun
dalam rantai pemanggilannya (sebuah helper, sebuah observer), seperti
`request()` di Laravel; nilainya `null` di luar request.

## Fitur route

- Verb: `get`, `post`, `put`, `patch`, `delete`, `options`, `any`,
  `match([...])`, `redirect`, `permanentRedirect`, `fallback`.
- Parameter: `{id}`, opsional `{id?}`, batasan `whereNumber`,
  `whereAlpha`, `whereUuid`, `whereIn`, `where('slug', regex)`.
- `group(..., prefix:, middleware:, name:)` bisa disarangkan sebebasnya.
- `apiResource('photos', PhotoController())` mendaftarkan `index`, `store`,
  `show`, `update` (PUT dan PATCH), dan `destroy` sebagai `photos/{photo}`,
  dengan nama `photos.index` dan seterusnya, persis seperti Laravel.
- `router.url('posts.show', {'id': 1})` membangun URL dari nama route; URL
  bertanda tangan (signed URL) tersedia untuk middleware `signed`.
- `dart run bin/dartisan.dart route:list` mencetak tabelnya.
- `dart run bin/dartisan.dart names:sync` menulis `lib/app/names.dart`: satu
  pembangun URL per route bernama (`Routes.postsShow(post: 1)`; parameter
  yang terlewat tidak bisa dikompilasi) serta `RouteNames`, `Abilities`,
  `RateLimiters`, `Guards`, `Disks`, dan `Connections`, sehingga editor
  menampilkan nama-nama milik aplikasi. Perintah ini mem-boot aplikasi untuk
  inspeksi: tanpa koneksi database, tanpa publisher metrik, tanpa mengirim
  apa pun; provider yang membutuhkan database saat boot membuatnya gagal
  dengan alasan itu. `names:sync --check` keluar dengan kode 1 bila berkasnya
  usang: di CI ia hanya butuh apa yang dibutuhkan boot (`.env` dengan
  `APP_KEY` bila aplikasi membacanya), tanpa layanan yang berjalan.
  `names:sync --boot` mem-boot aplikasi secara penuh, untuk provider yang
  butuh database saat boot.
  - Parameter: `{post}`, `:id`, `{post:slug}` (bernama `post`, dartdoc-nya
    menyebut kolomnya) dan wildcard `{path*}`/`*path` wajib (router tidak
    mencocokkan wildcard kosong); `{slug?}` opsional. Dartdoc setiap builder
    menampilkan method dan polanya (`GET /posts/{post}`).
  - Route adalah kode, jadi aplikasinya harus bisa dikompilasi: tambahkan
    route, jalankan `names:sync`, lalu pakai `Routes.x`. Route yang dihapus
    atau diganti namanya membuat kode pemakainya gagal dikompilasi, dan
    memang itu tujuannya.
  - Nama-nama itu diambil dari aplikasi yang di-boot dengan environment
    mesin tersebut: disk, koneksi dan guard yang dikonfigurasi, serta route
    atau limiter yang hanya didaftarkan di sebagian environment (misalnya
    hanya dengan `APP_DEBUG`), muncul dan hilang mengikutinya. Jalankan
    `names:sync` dan `names:sync --check` dengan environment yang sama,
    misalnya `APP_ENV=testing` di keduanya. `--check` yang gagal
    mencantumkan nama yang berbeda (`Disks -s3`, `Routes +posts.show`).

Route yang tidak dikenal menjawab `404 {"message": "The route api/x could not
be found."}`. Path yang dikenal dengan verb yang salah menjawab `405` dengan
header `Allow` dan pesan dari Laravel.

## Validasi dan respons yang dideklarasikan

Sebuah route bisa mendeklarasikan input dan output-nya, sehingga kernel
memvalidasi sebelum handler berjalan dan `dartisan openapi:generate`
mendokumentasikan keduanya:

- `.validates(const StorePostRequest())` menjalankan form request
  (`authorize()` → 403, rule → 422) sebelum handler;
  `.rules({'q': 'required|string'})` melakukan hal yang sama dengan rule
  inline (input query untuk `GET`). Handler membaca hasilnya dengan
  `request.validated()`, yang melempar exception bila route tidak
  mendeklarasikan validasi.
- `.returns(PostResource.schema, name: 'Post', shape: .paginated)`
  mendokumentasikan respons: `item` (`{"data": ...}`), `raw`, `collection`,
  `paginated`, `simplePaginated`, atau `cursorPaginated`, dibungkus amplop
  resource dan paginator dari Laravel. Schema bernama menjadi
  `components.schemas`.
- `.returnsFile(contentType: 'text/csv')` mendokumentasikan file sebagai
  gantinya (`Response.download`, `Excel.download`, stream): body biner dengan
  `Content-Disposition`. Respons `raw` dengan `RouteResponse.binarySchema`
  juga dianggap file. Client Flutter hasil generate mengembalikan byte dan
  nama filenya (`ApiFile`).
- `.action('PostController@store')` mencatat action controller
  (`x-daravel-action` di OpenAPI).

### Referensi API langsung

Secara lokal (`APP_ENV=local`), `GET /docs/api` menyajikan referensi
interaktif untuk setiap route (Scalar, seperti Laravel Scramble atau `/docs`
di FastAPI): path, parameter, schema request dan respons, serta client untuk
mengirim request, dengan bearer token untuk route `auth`.
`GET /docs/api.json` adalah dokumen OpenAPI 3.1 yang sama dengan yang ditulis
`dartisan openapi:generate` (`buildOpenApi`). `API_DOCS=true` menyalakannya
di environment lain dan `API_DOCS=false` mematikannya; `API_DOCS_PATH`
memindahkan path-nya. Halaman ini memuat Scalar dari jsDelivr, jadi browser
butuh akses internet; JSON-nya tidak.

`rulesToJsonSchema(rules)` adalah konversi yang dipakai untuk schema
request: key bertitik menjadi bersarang, `*` menjadi item array, `nullable`
menambahkan `null`, dan `min`/`max`/`between`/`size` dipetakan ke batas
yang sesuai dengan tipenya.

## Membaca input

Query string sudah ada di memori sejak awal, jadi pembaca bertipenya tidak
butuh `await`; body dibaca sekali secara asinkron, lalu input yang sudah
divalidasi tersedia secara sinkron:

```dart
router.get('/posts', (request) async {
  final page = request.queryInt('page', 1);          // ?page=2 → 2
  final drafts = request.queryBool('drafts');        // on, 1, true, yes
  final q = request.queryString('q');                // '' bila tidak ada
  final tags = request.queryInput['tags'];           // ?tags[]=a&tags[]=b → [a, b]
  ...
});

router.post('/posts', (request) async {
  final data = request.validated();                  // setelah .rules / .validates
  final title = data.string('title');
  final views = data.maybeInteger('views') ?? 0;
  ...
}).rules({'title': 'required|string', 'views': 'nullable|integer'});
```

`queryInt`, `queryDouble`, `queryBool`, dan `queryString` mengonversi
seperti padanan asinkronnya atas seluruh input (`await request.integer(...)`,
`float`, `boolean`, `string`), menerima notasi titik (`filter.page`), dan
melihat input transformer seperti `TrimStrings`, sebagaimana query bag
Laravel.

## Middleware

Middleware global dikonfigurasi di `bootstrap/app.dart`
(`withMiddleware((m) => m.use([...]))`), grup dengan `m.group('api', [...])`,
dan per route dengan `.middleware(const ['auth', 'can:update,post'])`.
Urutannya global → grup → route, diurutkan menurut daftar prioritas
middleware.

Exception menjadi response di tempat ia dilempar, sehingga middleware luar tetap
selesai dan `try` di sekitar `next` tidak menangkap apa pun. Baca
`response.exception`, sama seperti Laravel.

`.withoutMiddleware(['csrf'])` melepas middleware dari sebuah route, juga
yang dibawa oleh group di luarnya atau oleh middleware group. Setiap entry
melepas apa yang disebutnya, sama seperti Laravel:

- alias dengan parameter, `'throttle:60,1'`: middleware dari class itu
  dengan parameter tersebut, sehingga `'throttle:1,1'` dan `'throttle:api'`
  tetap berjalan;
- alias tanpa parameter, `'throttle'` atau `'csrf'`: semua middleware dari
  class itu, apa pun parameternya;
- tipe, `.withoutMiddleware<ThrottleMiddleware>()` atau
  `.withoutMiddleware([ThrottleMiddleware])`: semua middleware dari class
  itu;
- instance: instance itu, atau instance lain dari class yang sama yang
  setara dengannya (`==`);
- group, `'web'`: apa yang disebut oleh setiap entry group itu.

Alias menyebut class yang dibangunnya, sama seperti Laravel bila dua nama
merujuk ke satu class: dua alias dari satu class saling menyebut entry
masing-masing (`'throttle.strict:2,1'` melepas `'throttle:2,1'` bila
keduanya membangun `ThrottleMiddleware`), dan alias tanpa parameter
menyebut seluruh class-nya, juga bila alias itu didaftarkan sebagai satu
instance yang sudah dikonfigurasi (alias `'auth.admin'` untuk
`AuthenticateMiddleware(['admin'])` ikut melepas `'auth'`). Parameter
dibandingkan sebagaimana diterima alias, dipisah pada koma lalu di-trim:
`'throttle:60, 1'` sama dengan `'throttle:60,1'` (Laravel membandingkan
penulisannya), sedangkan `'throttle:60,1.0'` adalah entry lain. Tipe
menyebut class itu sendiri, bukan class turunannya (di Laravel nama class
juga menyebut turunannya).

Closure (`FunctionalMiddleware`) dilepas lewat closure itu sendiri, dan
lewat aliasnya hanya bila alias itu memberikan objek closure yang sama:
alias yang factory-nya membangun closure baru pada setiap panggilan tidak
menyebut satu pun. `.withoutMiddleware<FunctionalMiddleware>()` melepas
semua closure. Entry yang sudah dilepas tetap lepas, juga bila
`.middleware([...])` menambahkannya sesudahnya, dan middleware global tidak
tersentuh. Alias yang tidak bisa dibangun tanpa parameter (`can`) disebut
beserta parameternya (`'can:update,post'`) atau lewat tipenya
(`.withoutMiddleware<AuthorizeMiddleware>()`); bila disebut tanpa
parameter, alias itu ditolak saat route dikompilasi. `dartisan route:list`
dan dokumen OpenAPI menampilkan middleware yang berjalan pada sebuah route.

Alias juga bisa ditulis dengan `Mw`, sehingga editor menampilkan daftar alias
beserta parameternya dan alias yang salah ketik tidak bisa dikompilasi:

```dart
r.patch('/posts/{post}', update).middleware([
  Mw.auth(['token']),             // 'auth:token'
  Mw.can('update', ['post']),     // 'can:update,post'
  Mw.throttle('writes'),          // 'throttle:writes'
  Mw.cacheHeaders(noStore: true), // 'cache.headers:no_store'
]);
```

Setiap token adalah string alias itu sendiri, jadi token dan string bisa
dicampur dalam satu list. `Mw` mencakup alias yang didaftarkan Daravel
(`auth`, `can`, `throttle`, `cache.headers`, `feature`, `signed`). Alias yang
didaftarkan paket (`role`, `permission`, `session`, `csrf`, `teobiefy`, ...)
ditulis sebagai string: paket-paket itu belum punya token.

## Rate limiting

Limiter bernama didefinisikan di `withRateLimits` dan diterapkan dengan
`throttle:<name>`:

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#rate-limit -->
```dart
limiter.define(
  'writes',
  (request) => Limit.perMinute(30).by(request.ip),
);
```
<!-- /include -->

Respons membawa `X-RateLimit-Limit` dan `X-RateLimit-Remaining`; request
yang terkena batas mendapat `429 {"message": "Too Many Attempts."}` dengan
`Retry-After` dan `X-RateLimit-Reset`. `throttle:60,1` (tanpa limiter
bernama) menghitung per klien seperti Laravel: domain route yang cocok dan
alamat klien, tidak pernah header `Host` yang dikirim klien, sehingga semua
route di bawah batas itu pada satu domain berbagi bucket klien yang sama;
limiter bernama memakai key dari `Limit.by(...)`-nya sendiri. Batasnya
dibagi oleh setiap isolate dalam proses melalui coordinator. Seperti
Laravel, sebuah jendela dimulai pada hit pertama dan di-reset setelah
`decay`. Dengan beberapa isolate, key dengan batas longgar (32 percobaan
atau lebih) dilayani dari lease lokal kecil yang membesar untuk key yang
ramai dan mengembalikan hit yang tidak
terpakai: batasnya tidak pernah terlampaui (hit yang di-lease satu worker
bisa sejenak tidak tersedia bagi worker lain, paling lama 200 ms, juga saat
worker itu berhenti menerima request), dan coordinator tidak lagi dilibatkan
di setiap request: request bersamaan untuk satu key di satu worker berbagi
satu permintaan lease.

Fixed window bisa meloloskan sampai dua kali batas di sekitar reset.
`Limit.perMinute(60).slidingWindow()` juga menimbang jendela sebelumnya,
dan `.gcra()` meratakan batasnya (satu percobaan setiap decay / batas,
seluruh batas sebagai burst setelah periode sepi). Keduanya membutuhkan
`CACHE_LIMITER=redis` dengan [daravel_redis](redis.md#algoritma-rate-limit);
store lain menghitungnya sebagai fixed window.

Saat coordinator tidak menjawab tepat waktu (misalnya proses sedang
kelebihan beban), rate limiting bersifat fail-open: request diloloskan
tanpa dihitung dan sebuah peringatan dicatat di log (paling banyak sekali
per detik, beserta jumlah percobaan yang tidak dicatat), sehingga
coordinator yang lambat tidak pernah menjatuhkan situs. Hal yang sama
berlaku saat cache store di balik `CACHE_LIMITER=database` atau `redis`
gagal: request diloloskan alih-alih gagal dengan `500`. Batas yang menjaga kredensial
(login, OTP, reset password) sebaiknya fail-closed, agar membanjiri server
tidak mencabut batas tersebut: request seperti itu justru mendapat `429`
dengan `Retry-After: 1`.

```dart
limiter.define(
  'login',
  (request) => Limit.perMinute(5).by(request.ip).failsClosed(),
);
```

`ThrottleMiddleware(failClosed: true)` melakukan hal yang sama untuk setiap
batas pada satu middleware, dan `ProcessRateLimitStore(failClosed: true)`
untuk seluruh store.

## Subdomain

Group atau route bisa dibatasi untuk satu host:

```dart
router.group((r) {
  r.get('/', dashboard);
}, domain: 'admin.example.com');

router.group((r) {
  r.get('/exams/{exam}', show).scopeBindings();
}, domain: '{tenant:slug}.example.com');

router.get('/health', health).domain('api.example.com');
```

Parameter hanya satu label dan masuk ke `request.routeParams` sebelum parameter
path, sehingga `{tenant}` yang di-bind menjadi cakupan model sesudahnya. Route
dengan domain dicoba lebih dulu, dan host dicocokkan tanpa port serta tanpa
membedakan huruf besar. `router.url()` menghasilkan URL absolut pada host itu,
dengan skema dari base URL. Di belakang proxy, `TrustProxies` menentukan host
yang dipakai.

## Route model binding

Ikat parameter ke model secara eksplisit, karena handler Dart tidak punya tipe
parameter yang membedakan model dari id:

```dart
router.bindModel('author', Author.definition);
router.bindModel('post', Post.definition);

router.get('/posts/{post}', (request) => request.binding<Post>('post'));
router.get('/blog/{post:slug}', show);                  // lewat kolom lain
router.get('/authors/{author}/posts/{post}', show).scopeBindings();
```

`scopeBindings()` mencari setiap model lewat relasi model sebelumnya, sehingga
post milik author lain menjadi 404. Kolom kustom seperti `{author}/{post:slug}`
mengaktifkannya secara otomatis, sama seperti Laravel; `withoutScopedBindings()`
mematikannya, dan `router.group(..., scopeBindings: true)` memasangnya untuk satu
grup. Tanpa salah satunya, path bersarang tidak memeriksa kepemilikan.

`withTrashed()` juga menemukan model yang di-soft delete, dan
`missing((request) => ...)` menggantikan 404.

Kolom kustom dibandingkan dengan nilai dari URL sesuai tipe kolomnya, yang
dibaca Daravel dari database sekali per tabel (`Schema.getColumns`). Untuk
kolom integer, nilainya harus berupa integer seperti yang dibaca PostgreSQL
(spasi di sekelilingnya, tanda, dan nol di depan diterima, sehingga `007`
menemukan 7), dan kolom desimal menerima desimal polos. Nilai lain menjadi
404 di semua database. Laravel menjawabnya dengan 500 di PostgreSQL, dan di
MySQL mengikat baris hasil koersi nilai itu (`abc` menjadi 0). Kolom uuid,
tanggal, atau boolean yang diberi nilai berbentuk lain juga menjadi 404, begitu
pula primary key uuid.

## Padanan Laravel

Bagian lain dari Laravel yang ikut didukung, beserta API yang bisa dicari di pub.dev.

| Laravel | Daravel | API | Catatan |
| :-- | :-- | :-- | :-- |
| `Route::match($methods, ...)` | `router.match(methods, path, handler)` | `Router.match` |  |
| `Route::any(...)` | `router.any(path, handler)` | `Router.any` |  |
| `Route::fallback(...)` | `router.fallback(handler)` | `Router.fallback` |  |
| `Route::apiResource('photos', PhotoController::class)` | `router.apiResource('photos', PhotoController())` | `Router.apiResource` |  |
| `->whereUuid('id')` | `.whereUuid('id')` | `RouteEntry.whereUuid` |  |
| `/users/{user}/posts/{post:slug}` | path yang sama | `RouteEntry.bindingFields` |  |
| `->withTrashed() / ->missing(fn () => ...)` | `.withTrashed() / .missing((request) => ...)` | `RouteEntry.missing` |  |
