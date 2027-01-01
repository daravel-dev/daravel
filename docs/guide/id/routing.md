<!-- source: routing.md -->
<!-- sha256:8af524a64ddd -->
# Routing

Route didaftarkan di `routes/api.dart` (di-mount di bawah `/api`) dan
`routes/web.dart`. Handler menerima `Request` dan mengembalikan sebuah nilai:
`Response`, resource, model, map atau list (JSON), string (teks), atau
`null` (200 dengan body kosong, seperti di Laravel; `Response.noContent()` menjawab
204).

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#routing -->
```dart
// routes/api.dart
void apiRoutes(Router router) {
  final posts = PostController();

  router.get('/posts', posts.index).name('posts.index');
  router
      .get('/posts/{post}', posts.show)
      .name('posts.show')
      .whereNumber('post');

  router.group((router) {
    router
        .postValidated('/posts', const StorePostRequest(), posts.store)
        .name('posts.store')
        .returns(PostResource.schema, name: 'Post');
    router
        .patchValidated('/posts/{post}', const StorePostRequest(), posts.update)
        .name('posts.update');
  }, middleware: [Mw.auth(), Mw.throttle('writes')]);
}

// lib/app/http/controllers/post_controller.dart
final class PostController {
  Future<Object?> index(Request request) async => JsonResource.collection(
    await Post.query().scope('published').latest().paginate(),
    PostResource.new,
  );

  Future<Object?> show(Request request) async =>
      PostResource(await Post.findOrFail(request.param<int>('post')));

  Future<Object?> store(Request request, ValidatedData data) async =>
      PostResource(await Post.create(data.toMap())); // 201 Created

  Future<Object?> update(Request request, ValidatedData data) async {
    final post = await Post.findOrFail(request.param<int>('post'));
    await post.update(data.toMap());
    return PostResource(post);
  }
}
```
<!-- /include -->

Seperti di berkas route Laravel, sebuah route menyebut action controller,
dan closure dipakai untuk route satu baris. `postValidated` menjalankan form
request sebelum action dan memberikan input yang sudah divalidasi kepadanya;
resource dari model yang baru saja dibuat menjawab `201`.

### Route di luar `/api`
<!-- sha256:786c0ea8f643 -->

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
<!-- sha256:134b6691fade -->

- Verb: `get`, `post`, `put`, `patch`, `delete`, `options`, `any`,
  `match([...])`, `redirect`, `permanentRedirect`, `fallback`.
- Parameter: `{id}`, opsional `{id?}`, batasan `whereNumber`,
  `whereAlpha`, `whereUuid`, `whereIn`, `where('slug', regex)`.
- `group(..., prefix:, middleware:, name:)` bisa disarangkan sebebasnya.
- `apiResource('photos', PhotoController())` mendaftarkan `index`, `store`,
  `show`, `update` (PUT dan PATCH), dan `destroy` sebagai `photos/{photo}`,
  dengan nama `photos.index` dan seterusnya, persis seperti Laravel.
- `router.url('posts.show', params: {'post': 1})` membangun URL dari nama
  route; URL bertanda tangan (signed URL) tersedia untuk middleware
  `signed`. Parameter wajib yang tidak diisi atau kosong menghasilkan
  `ArgumentError`, seperti di Laravel. Begitu juga segmen `.` atau `..`, karena
  browser mengubahnya menjadi path lain. Segmen kosong dalam nilai wildcard
  dihilangkan: `/a//b` untuk `/files/{path*}` menjadi `/files/a/b`.
- Sebuah parameter mengambil satu segmen, kecuali bila batasannya
  mengizinkan garis miring, seperti di Laravel:
  `get('/{any}', spa).where('any', '.*')` menjawab setiap path yang tidak
  dimiliki route lain, termasuk `/` (tanpa parameternya), dan
  `whereIn('page', ['docs/start'])` menjawab path itu. Nilainya adalah teks
  path itu, termasuk segmen kosongnya: `ab//cd==` untuk `/leave/ab//cd==`.
  Bila beberapa parameter dalam satu route mengizinkan garis miring, yang
  pertama yang membuat semua batasan terpenuhi mengambil semua segmen
  lebihnya, dan yang lain masing-masing satu segmen. `{any*}` mengambil sisa
  path tanpa batasan dan tanpa segmen kosongnya.
- Nilai itu sudah didekode, jadi `%2F` atau `%5C` di URL menjadi `/` atau `\`
  di dalamnya, sedangkan Laravel tidak mencocokkan path seperti itu. Karena
  itu, nilai yang menjadi bagian dari path sebuah file perlu diberi batasan
  (`where('name', r'[\w-]+')`), atau dibuka lewat disk `Storage`, yang menolak
  path yang keluar dari root-nya.
- `url` mempertahankan garis miring dalam nilai seperti itu bila route itu
  menjawab path-nya dengan nilai yang sama. Garis miringnya di-escape bila
  route lain yang menjawab path itu, bila parameter lain akan mengambil
  sebagian nilainya, dan bila nilainya memiliki segmen kosong, `.`, atau
  `..`, supaya nilai itu kembali utuh.
- Path diterima seperti yang ditulis client. Garis miring di akhir tidak
  berpengaruh (`/posts/` sama dengan `/posts`), tetapi segmen kosong sebelum
  akhir path berpengaruh, seperti di Laravel: `//posts` dan `/posts//42`
  dijawab 404, kecuali ada route yang mengambil sisa path. Target dengan
  segmen `.` atau `..`, juga yang ditulis `%2e`, dijawab 400 sebelum apa pun
  dijalankan: client menyelesaikannya sendiri sebelum mengirim.
- Route mana yang menjawab tidak hanya bergantung pada urutan, berbeda
  dengan Laravel. Di setiap segmen, teks tetap didahulukan dari parameter,
  dan parameter dari `{path*}`: `/posts/latest` tetap menjawab meskipun
  `/posts/{post}` didaftarkan lebih dulu, sedangkan Laravel mengambil yang
  pertama cocok. Parameter yang mengambil beberapa segmen mendapat giliran
  setelah semua route lain, termasuk `{path*}` yang lebih dekat ke akar, dan
  setelah file `withStatic` yang ada. Di antara beberapa route seperti itu
  yang parameternya di tempat yang sama, yang memiliki lebih banyak segmen di
  belakangnya didahulukan, lalu yang memiliki teks tetap di sana:
  `/{page}/edit` menjawab `/docs/start/edit` meskipun `/{any}` didaftarkan
  lebih dulu. Bila tempatnya berbeda, yang lebih belakang didahulukan, karena
  di tempat parameter yang satunya ada teks tetap atau parameter biasa.
- Nama parameter tidak berpengaruh: `/items/{id}` dan `/items/{slug}` adalah
  path yang sama. Bila beberapa route memiliki method dan path yang sama,
  yang menjawab adalah yang didaftarkan pertama dan batasannya terpenuhi. Di
  Laravel, route yang ditulis persis seperti route sebelumnya, termasuk nama
  parameternya, menggantikan route itu; di sini route yang menggantikan route
  lain (misalnya dari sebuah package) harus didaftarkan sebelum route itu.
- Satu segmen adalah teks tetap atau satu parameter. `/files/{name}.{ext}`
  dan `/@{user}`, yang dipecah oleh Laravel, di sini menghasilkan
  `ArgumentError` saat route didaftarkan: pakai `/files/{file}` dengan
  `where('file', r'[\w-]+\.(?:pdf|csv)')` dan pecah nilainya di handler.
- `dart run bin/dartisan.dart route:list` mencetak tabelnya, dan
  `route:explain GET /posts/42` mengapa satu request cocok, meleset, atau
  menjalankan middleware-nya
  ([Menjelaskan sebuah request](#menjelaskan-sebuah-request)).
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
header `Allow` dan pesan dari Laravel. Dengan `APP_DEBUG=true` keduanya juga
menyebut [route yang mungkin Anda maksud](responses.md#halaman-error-debug).

## Validasi dan respons yang dideklarasikan
<!-- sha256:31396d77fa70 -->

Sebuah route bisa mendeklarasikan input dan output-nya, sehingga kernel
memvalidasi sebelum handler berjalan dan `dartisan openapi:generate`
mendokumentasikan keduanya:

- `.validates(const StorePostRequest())` menjalankan form request
  (`authorize()` → 403, rule → 422) sebelum handler;
  `.rules({'q': Rules.required().string()})` melakukan hal yang sama dengan
  rule inline (input query untuk `GET`). Handler membaca hasilnya dengan
  `request.validated()`, yang melempar exception bila route tidak
  mendeklarasikan validasi.
- `router.postValidated('/posts', const StorePostRequest(), posts.store)`
  adalah `post(...)` dengan `.validates(...)`, dan memberikan input yang
  sudah divalidasi kepada handler sebagai argumen keduanya, bertipe tipe
  input request itu (begitu juga `putValidated`, `patchValidated`, dan
  `deleteValidated`).
- `.returns(PostResource.schema, name: 'Post', shape: .paginated)`
  mendokumentasikan respons: `item` (`{"data": ...}`), `raw`, `collection`,
  `paginated`, `simplePaginated`, atau `cursorPaginated`, dibungkus amplop
  resource dan paginator dari Laravel. Schema bernama menjadi
  `components.schemas`.
  - `raw: true` di samping shape: route mengembalikan list atau paginator itu
    sendiri, bukan resource. Sebuah halaman paginator lalu punya angka dan
    URL-nya di sebelah `data`, tanpa `meta`.
  - `contentType: 'application/vnd.api+json'`: route mengembalikan
    `JsonApiResource`, selalu di bawah `data`. Schema-nya adalah schema satu
    resource object (`id`, `type`, `attributes`).
  - `shape: .raw` dengan schema seluruh body
    (`{"data": ..., "version": ...}`): setelah `ResourceWrapping.disable()`,
    untuk resource dengan data `additional` atau `withMeta`. Dokumen tidak bisa
    melihat bahwa data itu membuat resource berada di bawah `data`.
- `.returnsFile(contentType: 'text/csv')` mendokumentasikan file sebagai
  gantinya (`Response.download`, `Excel.download`, stream): body biner dengan
  `Content-Disposition`. Respons `raw` dengan `RouteResponse.binarySchema`
  juga dianggap file. Client Flutter hasil generate mengembalikan byte dan
  nama filenya (`ApiFile`).
- `.action('PostController@store')` mencatat action controller
  (`x-daravel-action` di OpenAPI).

### Referensi API langsung
<!-- sha256:d679fee0ad77 -->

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
request: key bertitik menjadi bersarang, `*` menjadi item array (atau
`additionalProperties` dari objek di bawah rule `map`), `nullable` menambahkan
`null`, juga ke nilai-nilai `in`, `confirmed` menambahkan field yang harus
mengulang field ini, dan `min`/`max`/`between`/`size` dipetakan ke batas
yang sesuai dengan tipenya. Bila `address.city` wajib, `address` juga wajib:
tanpanya, server menjawab 422. Di bawah `*` hanya elemen yang dikirim yang
diperiksa, jadi `items.*.id` tidak membuat `items` wajib.
`required|nullable` tidak membolehkan null, karena server menolaknya.

Field yang hanya dibutuhkan sebagian request bersifat opsional di schema, dan
`description`-nya menyebutkan syaratnya: `required_if:kind,company`
menghasilkan "Required when `kind` is `company`.", sedangkan
`exclude_unless:kind,company|required` menghasilkan "Ignored unless `kind` is
`company`. Required otherwise."

## Membaca input
<!-- sha256:9244074d2954 -->

Query string sudah ada di memori sejak awal, jadi pembaca bertipenya tidak
butuh `await`; body dibaca sekali secara asinkron, lalu input yang sudah
divalidasi tersedia secara sinkron:

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#reading-input -->
```dart
router.get('/posts', (request) {
  final page = request.queryInt('page', 1); // ?page=2 → 2
  final drafts = request.queryBool('drafts'); // on, 1, true, yes
  final q = request.queryString('q'); // '' when missing
  final tags = request.queryInput['tags']; // ?tags[]=a&tags[]=b → [a, b]
  return {'page': page, 'drafts': drafts, 'q': q, 'tags': tags};
});

router
    .post('/posts', (request) {
      final data = request.validated(); // after .rules or .validates
      final title = data.string('title');
      final views = data.maybeInteger('views') ?? 0;
      return {'title': title, 'views': views};
    })
    .rules({
      'title': Rules.required().string(),
      'views': Rules.nullable().integer(),
    });
```
<!-- /include -->

`queryInt`, `queryDouble`, `queryBool`, dan `queryString` mengonversi
seperti padanan asinkronnya atas seluruh input (`await request.integer(...)`,
`float`, `boolean`, `string`), menerima notasi titik (`filter.page`), dan
melihat input transformer seperti `TrimStrings`, sebagaimana query bag
Laravel.

## Middleware
<!-- sha256:81a3d83c968c -->

Middleware global dikonfigurasi di `bootstrap/app.dart`
(`withMiddleware((m) => m.use([...]))`), grup dengan `m.group('api', [...])`,
dan per route dengan `.middleware([Mw.auth(), Mw.can('update', ['post'])])`
(alias `'auth'` dan `'can:update,post'`). Urutannya global → grup →
route seperti yang ditulis, kecuali middleware yang disebut
`$middlewarePriority` Laravel. Pada sebuah route, middleware itu berjalan
menurut urutan daftar tersebut, bagaimana pun route dan grupnya
menuliskannya: cookie, sesi, `auth`, `throttle`, `auth.session`, binding
route, `can`. Jadi `['can:view,match', 'throttle:rooms']` sama dengan urutan
sebaliknya: throttle menghitung lebih dulu, juga permintaan yang kemudian
ditolak, dan policy menerima modelnya. Yang tidak disebut daftar itu tetap di
tempat ia ditulis, seperti di Laravel: middleware dari daftar yang harus
berjalan lebih awal dipindahkan tepat ke depan middleware yang harus
didahuluinya.

Middleware buatan sendiri berjalan sebelum binding bila mengimplementasikan
`RunsBeforeBindings`, mendapat tempat `auth` (atau yang lain dari daftar itu)
dengan `PrioritizedMiddleware`, dan berjalan sesudah binding dengan
`RunsAfterBindings`. `m.priority([...])` menaruh tipe yang disebutnya paling
depan, menurut urutannya; yang lain mengikuti aturan di atas. Route yang
membuat `can` berjalan sebelum modelnya di-bind ditolak saat boot.
`dartisan route:list` menampilkan urutan yang berjalan.

Route `withRouting(web:)` menjalankan middleware group `web`, seperti
`routes/web.php` di Laravel, bila aplikasi sudah mendaftarkannya saat route
dipasang (`withSession()` dari `daravel_session` mendaftarkannya, lihat
[Session](sessions.md)); tanpa group itu, route web tidak menjalankan group
apa pun. Bila `webMiddleware:` tidak diberikan dan sebuah route web
menjalankan sendiri middleware dari group itu (route menyebut group itu
atau salah satu middleware-nya dan tidak mengecualikannya dengan
`withoutMiddleware`; untuk group tanpa middleware, route menyebut group
itu), aplikasi memilih per group route apa yang dijalankan, seperti
sebelum 1.29: tidak ada route web yang dipasang di group itu, dan boot
mencatat notice (lihat [Upgrade ke 1.29](upgrading.md#upgrade-ke-129)). `webMiddleware:`
menyebut apa yang dijalankan sebagai gantinya, dan tidak ada yang
diputuskan dalam hal itu: `const []` untuk tidak ada, `['web', 'auth']`
untuk daftar Anda sendiri.

Route `withRouting(api:)` menjalankan middleware group `api` dengan cara
yang sama, seperti `routes/api.php` di Laravel
(`Route::middleware('api')`), bila aplikasi mendaftarkannya
(`m.group('api', [...])`); tanpa group itu, route api tidak menjalankan
group apa pun. `apiMiddleware:` menyebut apa yang dijalankan sebagai
gantinya: `const []` untuk tidak ada, `['api', 'auth']` untuk daftar Anda
sendiri. Keduanya terpisah: route web tidak menjalankan group `api` maupun
`apiMiddleware`; route api tidak menjalankan group `web` maupun
`webMiddleware`; dan probe health, `/metrics`, referensi API, route
`then:`, serta route yang dipasang sendiri oleh sebuah package (seperti
dashboard Pulse dan Horizon, log viewer, webhook pembayaran, dan dashboard
Reverb) tidak menjalankan group mana pun. Route api tetap
memakai `apiPrefix`-nya.

Sebuah route menjalankan setiap middleware sekali, di tempat ia pertama
muncul, seperti `Router::uniqueMiddleware` di Laravel menyisakan satu dari
masing-masing: group yang disebut lagi (`middleware: ['web']` di dalam
route web), instance yang sama, dan alias dengan parameter yang sama
(`'throttle:60,1'` dua kali) berjalan sekali, sedangkan `'throttle:30,1'`
adalah middleware lain. Dua closure adalah dua middleware kecuali keduanya
objek yang sama. Dua aturan adalah milik Daravel sendiri: instance yang
setara (`==`) dengan instance sebelumnya dari class yang sama dihitung
sama (di Laravel hanya objek yang sama), dan parameter dibandingkan
setelah di-trim, sehingga `'throttle:60, 1'` sama dengan `'throttle:60,1'`
(di Laravel keduanya berjalan). Dua alias dari satu class adalah dua
middleware kecuali keduanya memberikan instance yang sama (Laravel
menyisakan satu).

Bila route web dipasang di group `web`, group itu menjadi middleware
terluarnya: dengan `webMiddleware: ['web']`, middleware yang ditulis sebuah
group sebelumnya (`middleware: ['x', 'web']`) berjalan sesudahnya, sama
seperti di Laravel, kecuali prioritas middleware mengurutkannya lain;
`webMiddleware: ['x', 'web']` menaruhnya di depan, kecuali di situ pun
prioritas mengurutkannya lain. Bila
dibiarkan memutuskan sendiri, route seperti itu menyebut group tersebut,
sehingga tidak ada yang dipasang dan `x` berjalan lebih dulu, seperti di
1.28, kecuali prioritas middleware mengurutkannya lain. Group `api` juga menjadi middleware terluar route api
dengan cara yang sama, dan `apiMiddleware: ['x', 'api']` menaruh `x` di
depan.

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

`Mw` menuliskan alias-alias itu, sehingga editor menampilkan daftar alias
beserta parameternya dan alias yang salah ketik tidak bisa dikompilasi:

```dart
router
    .patchValidated('/posts/{post}', const StorePostRequest(), posts.update)
    .middleware([
      Mw.auth(['token']), // 'auth:token'
      Mw.can('update', ['post']), // 'can:update,post'
      Mw.throttle('writes'), // 'throttle:writes'
      Mw.cacheHeaders(noStore: true), // 'cache.headers:no_store'
    ]);
```

Setiap token adalah string alias itu sendiri, jadi token dan string bisa
dicampur dalam satu list. `Mw` mencakup alias yang didaftarkan Daravel
(`auth`, `can`, `throttle`, `cache.headers`, `feature`, `signed`). Alias yang
didaftarkan paket (`role`, `permission`, `session`, `csrf`, `teobiefy`, ...)
ditulis sebagai string: paket-paket itu belum punya token.

## Rate limiting
<!-- sha256:e793d9337233 -->

Limiter bernama didefinisikan di `withRateLimits` dan diterapkan dengan
`Mw.throttle('<name>')` (`throttle:<name>`):

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#rate-limit -->
```dart
limiter.define(
  'writes',
  (request) => Limit.perMinute(30).by(request.ip),
);
```
<!-- /include -->

Respons membawa `X-RateLimit-Limit` dan `X-RateLimit-Remaining`; request yang
terkena batas mendapat `429 {"message": "Too Many Attempts."}` dengan
`Retry-After` dan `X-RateLimit-Reset`. `throttle:60,1` (tanpa limiter bernama)
menghitung per pengguna seperti Laravel, dan tamu per domain route yang cocok
dan alamat klien, tidak pernah header `Host` yang dikirim klien, sehingga semua
route di bawah batas itu berbagi bucket pengguna yang sama; limiter bernama
memakai key dari `Limit.by(...)`-nya sendiri. Limiter yang mengembalikan
beberapa batas memberi masing-masing key sendiri, dengan sebuah kata di
depannya: `by('minute|$ip')` dan `by('day|$ip')`. Batas-batas dalam satu list
yang key-nya sama, atau tanpa key, juga dihitung sendiri-sendiri, tetapi dengan
nama tersendiri (lihat di bawah), yang tidak dimiliki batas yang dikembalikan
sendirian. Batasnya dibagi
oleh setiap isolate dalam proses melalui coordinator. Seperti Laravel, sebuah
jendela dimulai pada hit pertama dan di-reset setelah `decay`. Dengan beberapa
isolate, key dengan batas longgar (32 percobaan atau lebih) dilayani dari lease
lokal kecil yang membesar untuk key yang ramai dan mengembalikan hit yang tidak
terpakai: batasnya tidak pernah terlampaui (hit yang di-lease satu worker bisa
sejenak tidak tersedia bagi worker lain, paling lama 200 ms, juga saat worker
itu berhenti menerima request), dan coordinator tidak lagi dilibatkan di setiap
request: request bersamaan untuk satu key di satu worker berbagi satu
permintaan lease. Sebuah lease berakhir paling lambat bersama jendelanya, dan
perubahan jam sistem tidak mengakhiri maupun memperpanjang jendela.
`limiter.clear` langsung memulai hitungan sebuah key dari awal; selama paling
lama 200 ms worker lain masih bisa memakai hit yang sudah mereka lease
sebelumnya (jumlahnya tidak pernah lebih dari satu batas) atau menjawab `429`
dari memori.

Coordinator menyimpan hitungan untuk sekitar 100.000 key. Setiap kali
kelebihannya mencapai 6.250 key, jendela yang sudah berakhir dibuang. Hanya bila
yang tersisa masih lebih dari 100.000, jendela yang masih terbuka ikut dibuang
sampai jumlah itu: kira-kira yang hit-nya paling sedikit lebih dulu (yang
dibedakan adalah 1 hit, 2 sampai 3, 4 sampai 7, dan seterusnya), dan di antara yang
setara, yang paling lama tidak dipakai. Jadi banjir key yang masing-masing hanya
punya satu hit tidak menggusur login yang sudah gagal beberapa kali. Key yang
hitungannya dibuang mulai lagi dari nol, dan server mencatat peringatan saat itu
pertama kali terjadi sebelum jendelanya berakhir. `CACHE_LIMITER=database` atau
`redis` tidak punya batas seperti itu.

Fixed window bisa meloloskan sampai dua kali batas di sekitar reset.
`Limit.perMinute(60).slidingWindow()` juga menimbang jendela sebelumnya,
dan `.gcra()` meratakan batasnya (satu percobaan setiap decay / batas,
seluruh batas sebagai burst setelah periode sepi). Keduanya membutuhkan
`CACHE_LIMITER=redis` dengan [daravel_redis](redis.md#algoritma-rate-limit);
store lain menghitungnya sebagai fixed window.

Saat store penyimpan batas tidak bisa menghitung, server menghitung sendiri:
batas login 5 kali per menit menjadi 5 kali per menit di setiap server,
sehingga gangguan tidak mencabut batas itu dan tidak pula mengunci semua
orang. Dengan `CACHE_LIMITER=database` atau `redis`, penghitungnya adalah
coordinator, untuk semua isolate bersama-sama; selama coordinator tidak
menjawab tepat waktu (misalnya proses sedang kelebihan beban), penghitungnya
setiap isolate. Setiap proses punya coordinator sendiri: dengan
`APP_PROCESSES=4`, batas 5 itu menjadi sampai 20 per menit di server tersebut
selama gangguan. Sebuah peringatan dicatat di log, paling banyak sekali per
detik, beserta jumlah yang dilewati. Hitungan bersama berlanjut dari angka
terakhirnya begitu store kembali. Satu penghitung yang isinya bukan angka
(program lain menulis di bawah key-nya) dihitung di server dengan cara yang
sama sampai entrinya berakhir, juga untuk `limiter.tooManyAttempts` dan
`limiter.availableIn`; di SQLite, percobaan berikutnya memulainya dari awal.
Selama gangguan, keduanya membaca hitungan milik server sendiri, sehingga login
yang bertanya dulu sebelum menghitung juga dihentikan. `limiter.clear`
menghapus hitungan itu; hitungan di store tetap ada sampai window-nya berakhir.

Di dalam `DB.transaction` pada koneksi milik `CACHE_LIMITER=database`, limiter,
termasuk `attempt`, justru melempar error yang mengakhiri transaksi itu: di
PostgreSQL setiap error query, karena setiap query sesudahnya ditolak, dan di
database lain deadlock, lock timeout, atau error yang membuat SQLite melakukan
rollback. `attempts:` lalu mengulang transaksinya bila itu bisa menolong.
Tanyakan limiter sebelum transaksi dan panggil `clear` sesudahnya.

Batas yang harus berlaku di semua server apa pun yang terjadi bisa
fail-closed: selama store-nya tidak bisa menghitung, setiap request mendapat
`429` dengan `Retry-After: 1`, termasuk request user Anda sendiri.

```dart
limiter.define(
  'sms',
  (request) => Limit.perHour(3).by(request.ip).failsClosed(),
);
```

`ThrottleMiddleware(failClosed: true)` melakukan hal yang sama untuk setiap
batas pada satu middleware, dan `ProcessRateLimitStore(failClosed: true)`
untuk seluruh store. Dengan store seperti itu, `limiter.tooManyAttempts`,
`limiter.availableIn`, dan `limiter.clear` melempar error selama gangguan.
Ketiganya tidak mengenal `failsClosed()` milik sebuah batas: untuk batas yang
dihitung sendiri di kode, `limiter.attempt(..., failClosed: true)` yang
menolaknya.

Key sering berisi apa yang dikirim klien
(`Limit.by('$email|${request.ip}')`), sehingga panjangnya ditentukan klien,
dan limiter tidak pernah menyimpannya apa adanya: store menghitung di bawah
SHA-1 dari key itu, 40 karakter (`RateLimiter.storeKey`).
`ThrottleRequests` Laravel hanya meng-hash key milik middleware; di sini
`RateLimiter` meng-hash key di setiap method, sehingga pemanggilan dengan
key yang dihitung middleware (nama limiter, titik dua, lalu nilai
`Limit.by`) membaca dan menghapus counter yang sama:
`limiter.clear('login:$email|${request.ip}')` setelah login berhasil, atau
`limiter.attempts(...)`. Ini tidak berlaku untuk batas-batas yang dikembalikan
bersama oleh satu limiter dengan key yang sama atau tanpa key: key-nya berakhir
dengan `:attempts:<max>:decay:<milliseconds>`, jadi beri key sendiri bila kode
Anda menanyakannya. Sejak 1.28.0 counter disimpan di bawah hash: counter
yang dihitung sebelum upgrade tidak dibaca lagi, dan setiap batas mulai dari
awal satu kali.

Beberapa key dihitung sebagai satu bila bedanya hanya huruf besar-kecil, aksen
dan tanda lain pada huruf, bentuk lebar dan sempit, angka dari aksara lain,
karakter yang tidak terlihat, nol atau tanda plus di depan sebuah angka, atau
spasi, kecuali satu spasi di antara dua kata: database bisa menemukan satu akun
lewat semua ejaan itu, dan `Ana@x.io|203.0.113.7` memakai jatah percobaan yang
sama dengan `ana@x.io|203.0.113.7`. Beri limiter teksnya sendiri, bukan hash
buatan Anda: di dalam hash tidak ada lagi ejaan yang bisa dibandingkan. Hash
justru tepat untuk bagian key yang huruf besar-kecilnya membedakan dua hal,
misalnya kode voucher. Tanggal yang diketik orang punya ejaan yang bagi database
sama tetapi bagi limiter tidak (`1990-05-07`, `19900507`): parse dulu, atau
jangan masukkan ke key.

Key dalam ejaan polosnya, yaitu huruf kecil dan ASCII, butuh satu kali bolak-balik
ke cache store, yang lain tiga kali, jadi beri nama limiter dengan huruf kecil.

`limiter.clear` melupakan percobaan yang key-nya ditulis persis seperti yang
diberikan kepadanya. Bila di jendela waktu yang sama ada percobaan lain yang
ditulis dengan cara berbeda, percobaan itu tetap dihitung: orang yang login
sebagai `Ana@x.io` tidak membebaskan orang yang mencoba `ana@x.io`.

## Percobaan ulang yang aman
<!-- sha256:13991889b0ac -->

Sebuah ponsel mengirim `POST /orders`, server menulis pesanannya, lalu
jawabannya hilang di perjalanan pulang. Aplikasi tidak tahu bagian mana yang
gagal, dan mengirim ulang bisa menghasilkan pesanan kedua. `.idempotent()`
membuat pengiriman ulang aman:

```dart
router
    .post('/orders', orders.store)
    .middleware([Mw.auth(['token'])])
    .rules({'product_id': 'required|integer'})
    .idempotent();
```

Klien mengirim key pilihannya sendiri di header `Idempotency-Key`: key baru
untuk setiap pesanan, dan key yang sama setiap kali pesanan itu dikirim
ulang. Request pertama dijalankan; pengulangannya mendapat status, header,
dan body yang sama dengan tambahan `Idempotency-Replayed: true`, dan handler
tidak dijalankan. [Client Flutter](flutter-client.md#percobaan-ulang-yang-aman)
melakukannya sendiri. Laravel tidak punya opsi seperti ini di core-nya.
Header-nya mengikuti draft IETF `draft-ietf-httpapi-idempotency-key-header`.

| Request | Jawaban |
| :-- | :-- |
| tanpa key | berjalan seperti tanpa opsi ini; `400` dengan `.idempotent(required: true)` |
| key yang bentuknya salah: bukan 1 sampai 255 karakter ASCII yang terlihat, atau berisi koma, backslash, atau tanda kutip (tanda kutip pembungkus dari draft boleh ada, boleh tidak); atau header yang dikirim dua kali | `400` |
| key yang sama saat request pertama masih berjalan | `409` dengan `Retry-After` |
| key yang sama dengan path, query, atau body lain | `422` |
| key yang sama setelah jawaban di bawah 400, termasuk jawaban yang dirender dari exception di handler | jawaban itu |
| key yang sama setelah handler mulai berjalan dan jawabannya 5xx (exception, `503` dari handler sendiri, cache atau pool yang gagal di dalamnya, request yang dibatalkan karena timeout) | 5xx itu juga; handler tidak dijalankan lagi |
| key yang sama setelah 4xx (termasuk error validasi atau otorisasi yang dirender sebagai redirect), atau setelah 5xx yang muncul sebelum handler (maintenance, `throttle`, validasi yang dideklarasikan) | dijalankan lagi |
| key yang sama setelah handler menjawab di bawah 400, lalu sesuatu sesudahnya gagal (middleware, penyimpanan session, timeout route) | jawaban dari handler |
| key yang sama setelah transaksi yang dibuka middleware di sekeliling route di-rollback | dijalankan lagi; bila ada yang tersimpan di koneksi lain, `409` seperti di baris berikutnya |
| key yang sama setelah transaksi seperti itu, bila [tidak ada yang tahu apakah sudah di-commit](database.md#saat-tidak-ada-yang-tahu-apakah-sudah-di-commit) | `409` dengan `Idempotency-Replayed: true` dan tanpa `Retry-After`; handler tidak dijalankan |
| cache store tidak bisa dihubungi, terlalu lambat untuk menjaga key tetap terkunci, atau kehilangan transaksi yang membungkus route sebelum handler mulai | `503` dengan `Retry-After`; handler tidak dijalankan |
| key yang sama, tetapi catatan jawabannya rusak | `409` dengan `Idempotency-Replayed: true` dan tanpa `Retry-After`; handler tidak dijalankan |

**Siapa yang meminta.** Sebuah jawaban milik satu route, method, host, dan user,
jadi key yang kebetulan sama atau ditebak oleh user lain tidak pernah
menampilkannya. User-nya adalah user dari guard yang diloloskan `auth` (tanpa
`auth`, dari guard default), dan user 7 di dua guard adalah dua user:
pengulangan yang masuk lewat guard lain dijalankan lagi. Handler yang
bertanya sendiri ke sebuah guard (`request.user(guard: 'admins')`) harus
memasang `auth:admins` di route-nya. Tanpa itu, jawabannya menjadi milik user dari
guard default, atau milik tamu.
Tamu dibedakan dengan alamat kliennya, seperti pada
`throttle`; di belakang proxy yang tidak ada di `TRUSTED_PROXIES`, semua tamu
beralamat sama. Ponsel yang pindah dari Wi-Fi ke jaringan seluler berganti
alamat, dan pengulangannya dijalankan lagi: taruh route yang pengulangannya
penting di balik `auth`.

**Tenant.** Bagi framework, user 7 milik satu tenant dan user 7 milik tenant
lain adalah user yang sama. Tenant yang dibedakan lewat host sudah aman.
Aplikasi yang mengenali tenant dengan cara lain, misalnya lewat header, harus
memasukkannya ke scope. Tanpa itu, satu tenant bisa mendapat jawaban milik
tenant lain:

```dart
router
    .post('/orders', orders.store)
    .idempotent(scope: (request) => request.header('X-Tenant'));
```

Middleware yang mengenali tenant juga bisa mengatakannya sekali untuk semua
route:

```dart
IdempotentMiddleware.tellApart(request, 'tenant', tenant.id);
```

Team aktif dari [permission](permissions.md#teams) sudah dibedakan tanpa
keduanya, asalkan ditetapkan di middleware: di form request dan handler sudah
terlambat.

**Di mana ia berjalan.** Setelah semua middleware lain di route itu, di mana
pun Anda menulis `.idempotent()`: user yang sudah tidak berhak mendapat `401`
atau `403`, bukan jawaban yang tersimpan. Ia berjalan sebelum validasi yang
dideklarasikan, karena bisa jadi request pertamalah yang membuat
pengulangannya tidak valid (rule `unique` pada nomor pesanan). Dari form
request yang dideklarasikan dengan `.validates()`, hanya `authorize()` yang
ditanya lagi sebelum pengulangan mendapat jawaban tersimpan, dan jawaban
"tidak" menghasilkan `403`: pakailah untuk menentukan siapa yang berhak, bukan
apakah hal itu sudah pernah dilakukan. Pemeriksaan di dalam handler
(`Gate.authorize`, atau form request yang Anda jalankan sendiri) tidak
ditanya, karena handler tidak berjalan: taruh hak yang bisa dicabut di
middleware seperti `can:`, atau di `authorize()`.
[Model binding](#route-model-binding) berjalan lebih awal: bila handler
menghapus model yang di-bind route, seperti pada `DELETE /orders/{order}`,
pengulangannya mendapat `404` dari binding, bukan jawaban yang tersimpan.
Handler tidak berjalan dua kali, jadi client boleh menganggap `404` itu
sebagai sudah selesai. Bila pengulangan harus mendapat jawaban yang sama
dengan request pertama, cari modelnya di dalam handler, jangan lewat binding.

**Bukan untuk login.** Jawaban tersimpan tidak bisa memuat session:
pengulangan `POST /login` akan berkata "berhasil masuk" tanpa cookie yang
membuatnya benar, dan selama 24 jam key itu tidak bisa dipakai untuk login.
Jangan pasang `.idempotent()` di route yang hasilnya adalah session: login,
logout, langkah two-factor. Mengulang ketiganya sudah aman tanpa opsi ini.
Package session mencatat peringatan saat pertama kali handler route seperti
itu melakukan login atau logout, atau memberi session id baru, di bawah sebuah
key. Jawabannya tetap disimpan, karena checkout yang sekaligus login tidak
boleh berjalan dua kali. Nilai lain yang ditaruh handler di session, termasuk
flash, juga tidak ditaruh lagi oleh pengulangan, termasuk bila session-nya
gagal disimpan pada request pertama.

**Satu key, satu kali jalan.** Handler yang sudah meng-commit pesanan lalu
kehilangan cache menjawab `503`, begitu juga handler yang belum menulis apa
pun. Server tidak bisa membedakan keduanya, jadi 5xx dari handler yang sudah
mulai berjalan disimpan seperti jawaban sukses: pengulangannya mendapat
jawaban itu dengan `Idempotency-Replayed: true` dan tanpa `Retry-After`,
selama key itu masih disimpan. Mencoba lagi berarti request baru dengan key
baru, oleh orang atau program yang tahu apakah yang pertama meninggalkan
sesuatu. Ini juga berlaku saat Anda sedang memperbaiki handler yang melempar
exception: kirim key baru.

Handler yang tahu bahwa ia belum melakukan apa pun, misalnya karena penyedia
pembayaran ternyata mati sebelum ia menulis, bisa membebaskan key-nya: jawab
dengan 4xx. `409` dengan `Retry-After` dikirim ulang oleh client Flutter
dengan key yang sama:

```dart
throw const HttpException(
  409,
  'The payment provider is down.',
  headers: {'Retry-After': '10'},
);
```

**Yang tidak disimpan.** 4xx tidak disimpan, agar request yang sudah
diperbaiki bisa berhasil. Apa pun yang sudah ditulis
handler sebelum jawaban seperti itu akan ditulis lagi oleh request
berikutnya: menulislah di dalam transaksi. `Set-Cookie`, header milik
koneksi, stream, dan body di atas 256 KiB juga tidak disimpan. Pengulangan
request yang jawabannya berupa stream atau terlalu besar mendapat `409`
dengan `Idempotency-Replayed: true` dan tanpa `Retry-After`, dan tidak
dijalankan. Pengulangan membawa cookie yang
dipasang middleware session untuk pengirimnya, tetapi halaman di dalam
jawaban tersimpan masih memuat token CSRF dari jawaban pertama.

**Store-nya.** Jawaban disimpan selama 24 jam (`ttl:`) di `CACHE_STORE`, atau
di store yang Anda sebut dengan `store:`. Isinya adalah jawaban handler, jadi
store itu harus sama tertutupnya dengan database Anda. Semua proses yang
melayani route tersebut harus berbagi store yang sama: `database` atau
`redis`.

Tidak semua store menyimpan jawaban selama itu, dan pengulangan yang
jawabannya sudah hilang dijalankan lagi:

- `database` menyimpannya selama `ttl:` penuh.
- `redis` juga, kecuali bila Redis membuang key saat memorinya penuh
  (`maxmemory-policy` selain `noeviction`) atau restart tanpa persistence.
- `process`, yang menjadi default, tidak menjanjikannya. Store ini dibagi
  oleh isolate dalam satu proses, melupakan semuanya saat restart, berarti di
  setiap deployment, dan bila sudah berisi `CACHE_PROCESS_MAX_ENTRIES`
  (10 000) entri jenis apa pun, dan tidak ada yang kedaluwarsa, ia membuang
  yang paling lama tidak dipakai.
  Server mencatat peringatan saat pertama kali yang terbuang adalah jawaban
  tersimpan.
- `memory` sama seperti itu untuk tiap isolate sendiri, tanpa peringatan
  tersebut.

Di production pakailah salah satu dari dua yang pertama, untuk seluruh
aplikasi atau dengan `store:` untuk route itu saja; di sana `dartisan doctor`
memberi peringatan untuk dua yang terakhir. Server memberi peringatan untuk
store yang tidak dibagi antar-isolate, dan menolak menyala dengan store yang
tidak dibagi antarproses bila `APP_PROCESSES` di atas 1 atau `APP_CLUSTERED`
aktif. `cache:clear` juga menghapus jawaban-jawaban ini.

**Key memakan tempat.** Key dibuat oleh client, dan setiap key baru menyimpan
satu jawaban sampai 256 KiB (sekitar 350 KiB dalam bentuk tersimpan) selama
`ttl:` penuh. Framework tidak memasang batas sendiri, juga untuk tamu: 1.000
jawaban seperti itu memakan sekitar 370 MiB di store `process`, dan client
yang memenuhinya menggusur jawaban milik orang lain. Pasang `throttle` di
route yang boleh dipanggil tamu. Ia berjalan lebih dulu, jadi yang ditolaknya
tidak menyimpan apa pun. Di production, `dartisan doctor` menyebutkan route
yang tidak punya `throttle` maupun `auth`.

**Bila store-nya gagal.** Store yang tidak bisa dibaca menghasilkan `503`,
bukan eksekusi kedua, termasuk saat hanya data di Redis yang tidak terjangkau
sementara lock-nya masih bekerja. Semua store bawaan framework melaporkan
error seperti itu. Store buatan Anda sendiri yang `get`-nya menganggap error
sebagai key yang tidak ada harus mengimplementasikan `StrictReadCacheStore`:
tanpa itu middleware tidak bisa melihat kegagalannya, dan pengulangan
menjalankan handler lagi.

Store yang menggantung tanpa error menunda request selama batas waktu store
itu sendiri. Pada Redis, sebuah perintah menunggu paling lama
`REDIS_COMMAND_TIMEOUT` (1 detik), didahului paling lama
`REDIS_CONNECT_TIMEOUT` (2 detik) bila perlu koneksi baru. Pada `database`,
batasnya `DB_QUERY_TIMEOUT` (30 detik) dan `DB_CONNECT_TIMEOUT` (10 detik).
Kegagalan pertama mengakhiri request, jadi sebelum handler hanya ada satu
kali tunggu seperti itu, atau dua bila store mulai menggantung tepat setelah
memberikan lock. Setelah handler, jawaban dicoba ditulis sampai tiga kali
dengan total jeda 1,2 detik: store yang mulai menggantung di tengah jalan
menunda jawaban yang sudah selesai sekitar 4 detik pada Redis yang koneksinya
terbuka. Percobaan yang lebih lama dari `lockFor:` dianggap gagal, juga pada
store yang tidak punya batas waktu sendiri. Setelah itu client menerima
jawabannya, dan server terus mencoba
menyimpannya sekali per detik, selama 30 kali `lockFor:` atau selama timeout
request-nya, mana yang lebih lama. Pengulangan yang datang sementara itu
mendapat `503` atau `409`, bukan eksekusi kedua. Tersisa tiga keadaan yang
masih bisa menjalankannya lagi: proses berakhir saat store masih mati; store
mati lebih lama daripada percobaan tadi; atau lock-nya tidak bertahan
(gangguannya lebih lama dari `lockFor:`, atau store menyala lagi dalam keadaan
kosong) dan pengulangan datang sebelum percobaan pertama yang berhasil: dalam
satu detik, atau, bila sebuah percobaan masih menggantung di koneksi lama,
setelah batas waktu di atas mengakhirinya.

**Catatan yang rusak.** Listrik padam bisa meninggalkan file store `file` yang
terpotong, dan program lain bisa menimpa sebuah baris atau key Redis. Catatan
seperti itu masih menunjukkan bahwa key-nya pernah dipakai, tetapi tidak lagi
apa jawabannya. Server tidak bisa tahu apakah pesanannya jadi dibuat, jadi
pengulangan mendapat `409` yang final dan tidak dijalankan. Client harus
memastikannya dulu sebelum mengirim pesanan itu lagi dengan key baru: cari
pesanannya, atau tanyakan ke orang. Key itu bebas lagi setelah `ttl:`-nya
habis (key Redis yang ditulis program lain tanpa batas waktu tetap ada sampai
Anda menghapusnya). Untuk setiap pengulangan seperti itu log mencatat sebuah error berisi
route, store, dan nama entrinya, tanpa key dan jawabannya. Bila Anda tahu
request pertama tidak melakukan apa pun, hapus entri itu, dan key yang sama
akan dijalankan:

```dart
await Cache.store('redis').forget('idempotency:5f0c…');
```

**Ini bukan exactly-once.** Yang dicegah adalah request yang diulang. Jawaban
disimpan setelah handler selesai, bukan di dalam transaksi penulisan
database-nya. Bila proses mati di antara keduanya, key tetap terkunci selama
`lockFor:` (default 30 detik, paling sedikit 2), lalu pengulangannya
menjalankan handler lagi.

Handler bisa berjalan dua kali untuk satu key bila

- proses dimatikan setelah pesanan tersimpan dan sebelum jawabannya tersimpan,
- lock-nya hilang selagi handler masih berjalan: store dimulai ulang dalam
  keadaan kosong, membuangnya, atau tidak bisa dihubungi lebih lama dari umur
  lock itu,
- server diam lebih lama dari umur lock itu, misalnya mesin virtual yang dijeda,
  atau handler yang menghitung selama itu tanpa `await`: selama itu tidak ada
  yang memperpanjang lock-nya. Pekerjaan seperti itu tempatnya di
  [`Concurrency.run`](background.md) atau di sebuah job,
- lock-nya ada di store `database`, yang memakai jam server masing-masing, dan jam
  satu server lebih maju dari jam server lain sebanyak lebih dari dua pertiga
  `lockFor:` (default 20 detik): lock itu dikiranya sudah habis. Samakan jam semua
  server (NTP). `redis` memakai jamnya sendiri, atau
- store mati setelah handler selesai, lebih lama dari waktu server terus
  mencoba.

Handler juga dijalankan lagi setelah 4xx, apa pun yang sudah disimpannya
sebelum itu.

**Untuk uang, itu belum cukup.** Tulis key-nya di kolom dengan unique index,
dalam transaksi yang sama dengan pembayarannya: kali kedua lalu gagal dengan
`UniqueConstraintViolationException` dan pembayarannya ikut di-rollback. Untuk
pembayaran di penyedia luar, kirimkan key yang sama ke sana.

Lock milik handler yang lambat diperpanjang selama ia berjalan,
paling lama 30 kali `lockFor:` (default 15 menit) atau selama timeout
request-nya, mana yang lebih lama. Handler yang setelah itu masih berjalan,
karena yang ditunggunya tidak pernah menjawab, kehilangan key-nya, log
mencatatnya, dan pengulangan berjalan di sampingnya: naikkan `lockFor:` untuk
handler yang butuh waktu lebih lama.

**Transaksi yang membungkus route.** Di dalam `DB.transaction` yang dibuka
middleware, jawaban baru disimpan setelah transaksi itu commit, dan key-nya
tetap terkunci sampai saat itu. Setelah rollback, commit yang gagal, atau
request yang dibatalkan sebelum commit, tidak ada yang disimpan dan
pengulangannya menjalankan handler lagi, termasuk apa pun yang dilakukannya di
luar database. Yang disimpannya di koneksi database lain tidak ikut
di-rollback, jadi key-nya tetap terpakai dan pengulangannya mendapat `409`;
hanya `attempts:` dari transaksi itu yang menjalankannya lagi.
Dengan store `database`, buka transaksinya di dalam handler:
kalau tidak, lock-nya ikut transaksi itu dan tidak terlihat oleh yang lain
sampai commit. Pengulangan yang bertemu di sana saling menunggu, dan MySQL atau
MariaDB bisa mengakhiri salah satu transaksinya (deadlock, atau error 1020 di
MariaDB 11.6 ke atas). Sebelum handler mulai, jawabannya `503` dengan
`Retry-After`; dengan `DB.transaction(attempts: 3)` di middleware itu, server
mencobanya lagi sendiri. Di PostgreSQL pada `REPEATABLE READ` atau
`SERIALIZABLE`, pengulangan yang transaksinya dimulai sebelum request pertama
selesai tidak bisa membaca jawabannya: hasilnya `503` yang sama, dan percobaan
berikutnya mendapatkannya. Pada `SERIALIZABLE`, PostgreSQL juga bisa menolak
commit transaksi itu (error `40001`) saat route sudah menjawab: beri ia
`attempts`, kalau tidak, request-nya berakhir dengan `500` dan tidak ada
apa pun darinya yang disimpan.

**Kapan ia dianggap request lain.** Yang dibandingkan adalah path, query,
media type, dan body (untuk form dengan file: field-nya serta nama, tipe, dan
isi tiap file). [Signed URL](#signed-url) yang dibuat ulang punya tanda tangan
lain dan menghasilkan `422`; kirim lagi URL yang pertama, dan bila URL itu
sudah kedaluwarsa, pengulangannya mendapat `403` dari `signed`. Header lain
tidak dibandingkan: pengulangan dengan `Accept` atau `If-Match` yang berbeda
tetap mendapat jawaban tersimpan. `GET`, `HEAD`, dan `OPTIONS` di route yang
sama mengabaikan key.

**Body-nya.** Request yang membawa key dibandingkan dengan request pertama,
jadi body-nya dibaca sebelum handler berjalan. Body apa pun selain form
multipart ditampung utuh di memori, sampai batas body route tersebut: jangan
menaikkan batas itu terlalu tinggi di route seperti ini, juga bila handler-nya
membaca `request.bodyStream()`. File dalam form multipart dibaca seperti pada
`request.file(...)`; pakai itu, karena `request.bodyStream()` sudah kosong
setelahnya.

Middleware yang membaca `request.bodyStream()` tidak menyisakan apa pun untuk
dibandingkan: pengulangan yang membawa body lalu mendapat `409` dengan
`Idempotency-Replayed: true` dan tanpa `Retry-After`, dan tidak berjalan, baik
body-nya sama maupun berbeda. ([Engine native](deployment.md#engine-http-native-eksperimental)
menampung body sampai `HTTP_NATIVE_INLINE_BODY`, 1 MiB, di memori; body sekecil
itu bisa dibaca lagi dan tetap dibandingkan.) Middleware seperti itu memberi
tahu apa yang dibacanya, dan di kedua engine pengulangan dibandingkan dengan
itu:

```dart
IdempotentMiddleware.compareBody(request, checksum);
```

Untuk aplikasi browser
di origin lain, buka `Retry-After` dan `Idempotency-Replayed` di pengaturan
CORS Anda (`exposedHeaders`). Tanpa itu client tidak bisa melihatnya: ia
menganggap `409` dari request yang masih berjalan sebagai jawaban akhir, dan
mengirim ulang beberapa kali request yang sudah pasti gagal. Bila Anda
mendaftar `allowedHeaders` satu per satu, tambahkan `Idempotency-Key`.

## Subdomain
<!-- sha256:7e566574851f -->

Group atau route bisa dibatasi untuk satu host:

```dart
router.group((router) {
  router.get('/', dashboard);
}, domain: 'admin.example.com');

router.group((router) {
  router.get('/exams/{exam}', show).scopeBindings();
}, domain: '{tenant:slug}.example.com');

router.get('/health', health).domain('api.example.com');
```

Parameter hanya satu label dan masuk ke `request.routeParams` sebelum parameter
path, sehingga `{tenant}` yang di-bind menjadi cakupan model sesudahnya. Route
dengan domain dicoba lebih dulu, dan host dicocokkan tanpa port serta tanpa
membedakan huruf besar. Alamat IPv6 tidak cocok dengan domain mana pun. Di
belakang proxy, `TRUSTED_PROXIES` dan `TRUSTED_HEADERS` menentukan host yang
dipakai.

`router.url()` menghasilkan URL absolut pada host itu, dengan skema dari base
URL. Parameter host harus berupa nilai yang memang dilayani route: 1 sampai 63
huruf, angka, `-`, dan `_`, tanpa titik, dan memenuhi `where`-nya. Nilai lain
menghasilkan `ArgumentError`, juga pada `router.signedUrl()`. Tulis nama
internasional dalam bentuk ASCII-nya (`xn--bcher-kva`). Parameter di ujung
domain boleh membawa port, misalnya `localhost:8000` untuk `{host}`.

`router.fallback()` di dalam group dengan domain hanya menjawab pada host
domain itu, dan di sana didahulukan dari fallback tanpa domain.

## Signed URL
<!-- sha256:489e94b409b4 -->

```dart
router.get('/unsubscribe/{user}', unsubscribe)
    .name('unsubscribe')
    .middleware(['signed']);

final link = router.signedUrl(
  'unsubscribe',
  params: {'user': 1},
  expires: const Duration(days: 7),
);
```

`router.signedUrl` menambahkan `signature` (dan `expires`, dengan `expires:`)
ke URL route, absolut kecuali dengan `absolute: false`. Middleware `signed`
menjawab `403` untuk URL yang tanda tangannya tidak ada atau salah, atau yang
waktunya sudah lewat. Tanda tangannya adalah HMAC-SHA256 dari path dan query
string, yaitu yang ditandatangani Laravel untuk URL relatif
(`URL::signedRoute(..., absolute: false)`), dan kuncinya adalah `APP_KEY`
apa adanya, termasuk awalan `base64:`, seperti di Laravel. Jadi aplikasi
Laravel dengan `APP_KEY` yang sama menerima URL ini pada route dengan
middleware `signed:relative`-nya, dan Daravel menerima URL relatif yang
ditandatangani Laravel. Tanda tangan absolut, bawaan Laravel, mencakup skema
dan host sehingga tidak lolos di sini; begitu juga URL dari route dengan
domain, yang host-nya ditandatangani Daravel dengan bentuknya sendiri.

Signed URL berlaku untuk path dan query yang ditandatangani: bila route-nya
punya domain, hanya pada host tersebut; bila tidak, pada semua host. Path yang
diawali `//` tidak termasuk: pada route tanpa domain, path seperti itu tidak
ditandatangani dan tidak diterima. Di `query:`, nama `signature` dan `expires`
sudah dipakai, seperti di Laravel. Tambahkan `#fragment` setelah URL
ditandatangani, karena browser tidak mengirimkannya.

Setelah rotasi kunci, URL yang ditandatangani dengan kunci di
`APP_PREVIOUS_KEYS` tetap lolos selama kunci itu tercantum (dan sampai URL
kedaluwarsa, bila punya waktu kedaluwarsa); URL baru ditandatangani dengan
`APP_KEY`. Mencantumkan kunci lama di sana menghidupkan kembali URL yang
ditandatangani dengannya, dan menghapusnya mencabut URL itu. Kunci sebelumnya
hanya dihitung bila berupa `base64:` dengan 32 byte, seperti yang diharuskan
untuk `APP_KEY`, atau 32 byte apa adanya, seperti yang diterima Laravel, dan
bila paling sedikit 16 byte tersisa setelah byte nol di ujungnya dibuang:
HMAC mengisi kunci dengan byte nol, sehingga placeholder yang seluruhnya nol
sama dengan kunci kosong, yang dimiliki siapa saja. Entri lain yang tidak
kosong dilewati, dan boot mencatat peringatan yang menyebut posisinya di
daftar, bukan nilainya; entri kosong dilewati tanpa peringatan. `APP_KEY`
yang seluruhnya byte nol hanya bisa boot dengan `APP_ENV=testing`; di sana
kunci itu tidak meloloskan signed URL apa pun, termasuk yang ditandatangani
aplikasinya sendiri, dan boot mencatat peringatan.

Daravel 1.28 dan sebelumnya memakai byte hasil decode kunci `base64:` sebagai
kunci HMAC. URL seperti itu tetap lolos, dengan `APP_KEY` maupun dengan tiap
kunci sebelumnya. `SIGNED_URL_DECODED_KEY=true` menandatangani URL baru dalam
bentuk lama itu, selama server dengan 1.28 atau sebelumnya masih harus
menerimanya (saat rolling deploy, atau agar rollback tetap mungkin); Laravel
tidak menerimanya. Penerimaan bentuk hasil decode inilah yang membuat URL
yang ditandatangani 1.28 dan sebelumnya tetap lolos; karena mengubah apa yang
lolos, penerimaan itu hanya akan dihapus di rilis minor, dengan catatan
upgrade breaking, tidak pernah di rilis patch.

## Route model binding
<!-- sha256:068180d8f286 -->

Ikat parameter ke model secara eksplisit, karena handler Dart tidak punya tipe
parameter yang membedakan model dari id:

```dart
router.bindModel('author', Author.definition);
router.bindModel('post', Post.definition);

router.get('/posts/{post}', (request) => request.binding<Post>('post'));
router.get('/blog/{post:slug}', show); // lewat kolom lain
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

## Menjelaskan sebuah request
<!-- sha256:6ea31a5a0321 -->

`route:explain` menjawab mengapa satu request sampai ke sebuah route,
meleset darinya, atau menjalankan middleware yang dijalankannya, tanpa
menyalakan server:

```bash
dart run bin/dartisan.dart route:explain GET /posts/42
dart run bin/dartisan.dart route:explain POST /webhooks/stripe --json
dart run bin/dartisan.dart route:explain GET /dashboard --host=admin.example.com
dart run bin/dartisan.dart route:explain GET https://acme.example.com/exams/7
```

Untuk request yang cocok, perintah ini menampilkan nama, method, URI,
action, dan domain route. Setiap parameter dilengkapi asalnya dan
constraint yang diperiksa saat lookup (`where` atau `Router.pattern`).
Jika nama parameter pada path dan host sama, nilai dari path diutamakan.
Nilai default diberikan setelah lookup sehingga constraint tidak diperiksa
untuk nilai tersebut.

Daftar binding menampilkan model, kolom, scope, dan apakah pencarian
mencakup model yang di-soft delete. Jika scope bergantung pada apakah
resolver khusus `Router.bind` mengembalikan model, JSON menampilkan
`scoped: null`. Daftar berhenti pada primary key integer atau bertipe
khusus yang tidak valid. Handler `missing()` milik route akan menjawab
jika ada. Jika tidak, responsnya 404.

Middleware ditampilkan sesuai urutan konfigurasi, beserta asalnya
(global, grup, route, atau binding) dan nama grup seperti `web`.
Middleware setelah binding yang ditolak ditandai `unreachable`. Perintah
ini juga menunjukkan entri duplikat dan entri yang dikecualikan oleh
`withoutMiddleware`.

Untuk request yang meleset, perintah ini menampilkan 405 beserta method
yang diizinkan atau 404. Untuk setiap route dengan bentuk path yang sama,
perintah ini menjelaskan method, constraint, atau domain yang membuatnya
tidak cocok. Respons `OPTIONS` otomatis, route fallback (hanya `GET` dan
`HEAD`), dan penerusan oleh `withUpstream` juga ditampilkan. Exit code
bernilai 0 jika route cocok, sekalipun binding akan gagal. Semua hasil
lainnya, termasuk fallback, menghasilkan exit code 1. Bila aplikasi gagal
boot, atau gagal saat menjelaskan request, exit code-nya 2 dan tidak ada
laporan yang ditulis: file yang ditulis `--output` pada run sebelumnya tetap
seperti semula.

`--host` mengesampingkan host dari URL absolut, yang diutamakan atas
`APP_URL`. Path yang diawali `//` tetap memakai kedua garis miring.
Query string diabaikan. Dengan `--json`, stdout berisi hasil
`RouteExplanation.toJson()` ditambah `request.hostFrom`. Pesan saat boot
dan shutdown masuk ke stderr. Output dari detached task milik aplikasi
(`runDetached`) selama boot tidak dialihkan dan bisa masuk ke stdout. Jika
laporan dibaca oleh sebuah tool, gunakan `--output=<path>`: file tersebut
hanya berisi laporan, berupa JSON dengan `--json` atau teks tanpanya. Perintah ini juga tersedia lewat
`run_command` di `mcp:serve --allow-write`.

CLI melakukan boot aplikasi secara penuh seperti pada `route:list`.
Service provider dapat menjalankan query database. Perintah ini memanggil
`HttpKernel.explain(method, path, host:)` yang memakai lookup router dan
urutan middleware kernel. Metode ini melewati query binding milik
framework dan tidak memanggil middleware, resolver binding, atau handler
route. Fungsi `IdType.parse` yang disediakan aplikasi tetap dipanggil dan
dapat menjalankan query. Berikan method dan host seperti setelah
middleware global menangani field `_method` pada form atau host yang
diteruskan proxy tepercaya.

## Padanan Laravel
<!-- sha256:b47a20cd245b -->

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
