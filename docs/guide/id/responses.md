<!-- source: responses.md -->
<!-- sha256:685a3c632b99 -->
# Respons dan resource

Handler bisa mengembalikan `Response.json(data, status: 201)`,
`Response.text`, `Response.html`, `Response.redirect`, `Response.stream`,
`Response.noContent()`, `JsonSerializable` atau `Responsable` apa pun, map,
list, model, dan paginator. Tanggal diserialisasi seperti `toJSON()` dari
Carbon: UTC dengan mikrodetik, `2026-01-02T03:04:05.000000Z`.

`Response.json(data, phpCompatible: true)` menulis byte `json_encode()` PHP
sebagai gantinya: `/` menjadi `\/`, karakter non-ASCII menjadi escape `\u`,
dan map kosong menjadi `[]` (array PHP kosong). Objek yang harus tetap
`{}` saat kosong, seperti `(object) []` di PHP, ditulis sebagai
`PhpObject('stdClass', {...})`. Pakai opsi ini saat client membandingkan
atau menandatangani body yang dulu dikirim endpoint Laravel.

## Cookie
<!-- sha256:1798cf651520 -->

```dart
final theme = request.cookie('theme', 'light');
return Response.json({'theme': theme})
    .withCookie('theme', 'dark', maxAge: 30.days)
    .withoutCookie('legacy');
```

`request.cookies` berisi semua cookie, di-decode seperti `$_COOKIE` di PHP.
`withCookie` menambahkan header `Set-Cookie` dengan format yang dikirim
Laravel, dengan default Laravel (`path=/`, `httponly`, `samesite=lax`);
tanpa `maxAge`, cookie berlaku selama sesi browser (`30.days` adalah
singkatan durasi Daravel, lihat [Helper](helpers.md#waktu)). Nilai dikirim apa
adanya, dan cookie yang dienkripsi Laravel terbaca sebagai payload
terenkripsinya, kecuali di route dengan middleware
`encrypt_cookies` dari [`daravel_session`](sessions.md#cookie), yang termasuk
dalam group `web`-nya.

## API resource
<!-- sha256:5527f5ab2855 -->

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#resource -->
```dart
final class PostResource extends JsonResource<Post> {
  PostResource(super.resource);

  /// Documents the item for `dartisan openapi:generate` (`.returns(...)`).
  static const Map<String, Object?> schema = {
    'type': 'object',
    'properties': {
      'id': {'type': 'integer'},
      'title': {'type': 'string'},
      'published': {'type': 'boolean'},
    },
  };

  @override
  Map<String, Object?> toArray(Request? request) => {
    'id': resource.id,
    'title': resource.title,
    'published': resource.published,
  };
}
```
<!-- /include -->

- Resource tunggal dibungkus dalam `{"data": {...}}`.
- `JsonResource.collection(items, PostResource.new)` membungkus list, dan
  untuk paginator menghasilkan `{data, links: {first, last, prev, next},
  meta}` dari Laravel, dengan `meta` berisi array paginator tanpa `data` dan
  URL-nya.
- `when`, `whenLoaded`, `mergeWhen`, `additional({...})`, dan
  `withMeta(request)` (`with()` dari Laravel) tersedia. Key yang diberikan
  oleh sebuah entri dan sebuah merge mempertahankan nilai yang datang lebih
  dulu, seperti di Laravel, dan `whenLoaded` memberi null untuk relasi yang
  sudah dimuat tetapi null, tanpa memanggil fungsinya.
- `ResourceWrapping.wrap('items')` memakai key selain `data`, juga untuk
  baris-baris sebuah halaman paginator; `ResourceWrapping.disable()`
  menghilangkannya. Halaman paginator lalu tetap di bawah `data`, begitu juga
  item atau list yang punya data `additional` atau `withMeta` di sebelahnya,
  seperti di Laravel. Dokumen OpenAPI dan client Flutter hasil generator
  mengikutinya, jadi panggil di tempat aplikasi dibangun, bukan di dalam
  request.
- Tiga jawaban tidak mengikutinya. `JsonApiResource` selalu memakai `data`,
  begitu juga paginator yang dikembalikan sebuah route tanpa resource.
  Resource yang punya field bernama sama dengan key itu (notifikasi yang
  punya `data`) tidak dibungkus, seperti di Laravel. Client Flutter membaca
  ketiganya. Dokumen mengenali yang terakhir dari schema-nya; untuk dua yang
  lain, route-lah yang
  [menyatakannya](routing.md#validasi-dan-respons-yang-dideklarasikan).

### JSON:API
<!-- sha256:1f1a68472432 -->

`JsonApiResource` menulis bentuk JSON:API v1.1 yang sama dengan Laravel 13, dengan
content type `application/vnd.api+json`.

```dart
final class PostJsonApiResource extends JsonApiResource<Post> {
  PostJsonApiResource(super.resource);

  @override
  String toType(Request? request) => 'posts';

  @override
  Map<String, Object?> toArray(Request? request) => {'title': resource.title};

  @override
  Map<String, JsonApiRelationship<Model>> toRelationships(Request? request) => {
    'author': JsonApiRelationship<User>(UserJsonApiResource.new),
  };
}

// di mana UserJsonApiResource extends JsonApiResource<User>
router.get(
  '/posts/{post}',
  (request) async =>
      PostJsonApiResource(await Post.findOrFail(request.param<int>('post'))),
);

router.get(
  '/posts',
  (request) async => JsonApiResource.collection(
    await Post.query().paginate(perPage: 20),
    PostJsonApiResource.new,
  ),
);
```

`?fields[posts]=title` mempersempit attribute, dan `?include=author,comments.user`
menambahkan relationship dan `included`. Relationship hanya muncul kalau diminta,
dan nama yang tidak dikenal diabaikan, seperti di Laravel. Untuk resource yang
dikembalikan route, kernel memuat yang diminta query sebelum menulis response, per
halaman. Kalau dipanggil di tempat lain, yang belum dimuat tidak disertakan.

`included` memuat satu objek sekali saja, berapa pun induk yang menyebutnya.
Relasi many-to-many adalah pengecualian, seperti di Laravel: objek yang sama
dengan isi berbeda untuk induk lain, misalnya data pivot di `meta`, muncul lagi.
`resolver:` sebuah relationship memberikan modelnya, sebuah `JsonApiResource`,
atau sebuah `JsonApiCollection`.

`toType` tidak punya default, karena menamainya dari nama class butuh reflection.
`toId` default-nya primary key model. `toLinks` dan `toMeta` menambahkan member itu,
dan `JsonApiResource.configure(version: '1.1')` menambahkan `jsonapi`.
`maxRelationshipDepth` membatasi kedalaman `include`, default 5.

### JSON Schema
<!-- sha256:03cd401a265c -->

`JsonSchema` membangun dokumen schema, seperti `Illuminate\JsonSchema` di Laravel.

```dart
final schema = JsonSchema.object({
  'name': JsonSchema.string().required().max(255),
  'age': JsonSchema.integer().min(0).nullable(),
  'tags': JsonSchema.array().items(JsonSchema.string()),
}).withoutAdditionalProperties();

schema.toArray();
```

`default` dan `enum` adalah kata kunci Dart, jadi namanya `defaultTo` dan
`enumValues`.

## HTML
<!-- sha256:8b43e82d872d -->

`package:daravel/html.dart` membangun halaman dari fungsi Dart, bukan dari
template Blade. Teks dan nilai atribut selalu di-escape; markup yang harus
ditulis apa adanya melewati `raw()`, seperti `{!! !!}` di Blade. Node yang
dikembalikan handler dikirim sebagai `text/html`:

```dart
import 'package:daravel/html.dart';

HtmlNode userCard(User user) => div(classes: 'card', [
  h2([user.name]), // di-escape
  p(classes: 'muted', [user.email]),
  if (user.isAdmin) span(classes: 'badge', ['Admin']),
]);

router.get(
  '/users/{id}',
  (request) async => document(title: 'Profile', [
    mainEl([userCard(await User.findOrFail(request.param<int>('id')))]),
  ]),
);
```

Child berupa node, string (teks yang di-escape), angka, `null` (dilewati),
dan list bersarang, sehingga `if` dan `for` bisa dipakai di dalamnya. Ada
helper untuk elemen umum (`div`, `span`, `p`, `h1`–`h3`, `a`,
`ul`/`ol`/`li`, tabel, `form`, `input`, `label`, `button`, `img`, `meta`,
`link`, `br`, `hr`, …), `el(tag, ...)` untuk elemen lain, dan atribut dengan
`true` menulis atribut tanpa nilai (`required`) serta `false`/`null`
menghilangkannya. Setiap helper elemen menerima `id`, `classes`, dan
`attributes` dengan nama (`el()` menerimanya menurut urutan:
`el('details', [...], null, null, {'open': true})`), dan `attributes` ditulis paling akhir, sehingga
`link(rel: 'stylesheet', href: ..., attributes: {'integrity': ...})` atau
`tbody(id: 'rows', [...])` tidak perlu `el()`. Import-nya terpisah karena
nama seperti `a`, `p`, dan `text` akan bentrok dengan variabel biasa.
`escapeHtml` (`e()` dari Laravel) diekspor oleh
`package:daravel/daravel.dart` dan `package:daravel/html.dart` sebagai satu
deklarasi yang sama, jadi satu file bisa meng-import keduanya.

`script(src: '/js/app.js', defer: true)` menulis script eksternal
(`module: true` menulis `type="module"`, dan `nonce`, `integrity`, serta
`crossorigin` juga tersedia sebagai parameter). `script(content: ...)` dan
`style(css)` menulis kode inline apa adanya, tanpa escape, jadi isinya harus
kode tepercaya; `</script` atau `</style` di dalamnya ditulis `<\/script`
(`<\/style`) sehingga tidak bisa menutup elemen. Untuk memberikan data ke
script, jangan menyisipkannya ke `content`: `jsonScript(data, id: 'props')`
menulis `<script type="application/json">` dengan `<`, `>`, dan `&`
di-escape, yang dibaca halaman dengan
`JSON.parse(document.getElementById('props').textContent)`.

### Layout dan komponen
<!-- sha256:b64dc6f8e672 -->

`@extends`/`@yield` dan komponen `<x-card>` dengan slot dari Blade cukup
ditulis sebagai fungsi biasa: layout menerima satu parameter untuk setiap
bagian yang di-yield, dan komponen menerima satu parameter untuk setiap slot
(slot default adalah `body`):

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#html-layout -->
```dart
/// The site layout (Blade's `@extends('layouts.app')`): every `@yield` and
/// `@stack` is a parameter, and `body` is the default slot.
HtmlDocument appLayout({
  required String title,
  required List<Object?> body,
  List<Object?> head = const [],
  List<Object?> scripts = const [],
  String? csrfToken,
}) => document(
  title: '$title | Example',
  head: [
    link(rel: 'stylesheet', href: '/css/app.css'),
    ...head,
  ],
  // htmx sends these headers with every request from the page.
  bodyAttributes: {
    if (csrfToken != null)
      'hx-headers': jsonEncode({'X-CSRF-TOKEN': csrfToken}),
  },
  [
    header(classes: 'topbar', [
      a(['Home'], href: '/'),
    ]),
    mainEl(id: 'content', body),
    script(src: '/js/htmx.min.js', defer: true),
    ...scripts,
  ],
);

/// A component with named slots (Blade's `<x-card>` with `$title`, the
/// default slot and `<x-slot:actions>`).
Element card({
  required Object? title,
  required List<Object?> body,
  List<Object?>? actions,
}) => article(classes: 'card', [
  h2(classes: 'card-title', [title]),
  div(classes: 'card-body', body),
  if (actions != null) footer(classes: 'card-actions', actions),
]);
```
<!-- /include -->

Sebuah halaman lalu cukup ditulis
`appLayout(title: 'Posts', body: [card(title: ..., body: [...])])`.
`document(bodyAttributes: {...})` mengatur atribut `<body>`.

### htmx
<!-- sha256:1eb85eecadaf -->

Request htmx mengirim `HX-Request: true`, dan `package:daravel/html.dart`
membacanya sebagai `request.isHtmx` (beserta `isHtmxBoosted`, `htmxTarget`,
dan `htmxTrigger`). Handler menjawab request htmx dengan fragment yang akan
di-swap, berupa `HtmlNode` apa pun, dan menjawab browser dengan halaman
utuh:

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#htmx -->
```dart
Element postRow(Post post) => tr(id: 'post-${post.id}', [
  td([post.title]),
  td([
    if (post.published)
      'Published'
    else
      button(
        ['Publish'],
        attributes: {
          'hx-post': '/posts/${post.id}/publish',
          'hx-target': 'closest tr',
          'hx-swap': 'outerHTML',
        },
      ),
  ]),
]);

void webRoutes(Router router) {
  router.get('/posts', (request) async {
    final rows = tbody(id: 'posts', [
      for (final post in await Post.all()) postRow(post),
    ]);
    // htmx asks for the rows only; a browser gets the whole page.
    if (request.isHtmx) {
      return rows;
    }
    return appLayout(
      title: 'Posts',
      body: [
        card(
          title: 'Posts',
          body: [
            table([rows]),
          ],
        ),
      ],
    );
  });

  // The answer is the fragment htmx swaps in: the updated row.
  router.post('/posts/{id}/publish', (request) async {
    final post = await Post.findOrFail(request.param<int>('id'));
    await post.update({'published': true});
    return postRow(post);
  });

  // `HX-Redirect` for htmx (which would swap a followed 302 into the
  // target), an ordinary 303 for a plain form.
  router.post('/posts/clear', (request) async {
    await Post.query().delete();
    return htmxRedirect(request, '/posts', status: 303);
  });
}
```
<!-- /include -->

- **Redirect.** Browser mengikuti `302` di dalam request htmx, lalu htmx
  men-swap halaman tujuannya ke dalam target. `htmxRedirect(request, url)`
  menjawab request htmx dengan `200` dan `HX-Redirect: url`, yang diubah
  htmx menjadi pemuatan halaman penuh, dan menjawab request lain dengan
  redirect biasa (berikan `status: 303` setelah `PUT`, `PATCH`, atau
  `DELETE`).
- **CSRF.** Dengan [session](sessions.md#csrf), `POST`, `PUT`, `PATCH`, dan
  `DELETE` memerlukan token. Taruh token di `hx-headers` pada `<body>`, yang
  dikirim htmx bersama setiap request dari halaman tersebut:
  `appLayout(csrfToken: request.session.token, ...)` di atas menulis
  `<body hx-headers='{"X-CSRF-TOKEN": "..."}'>`.

## Caching dan kompresi
<!-- sha256:39fb7f9d3bab -->

Middleware `cache.headers` dari Laravel memasang `Cache-Control`, `ETag`,
dan `Last-Modified` pada respons `GET`/`HEAD` yang sukses, dan menjawab
`304 Not Modified` bila salinan di client masih terbaru:

```dart
router.get('/catalog', catalog).middleware([
  Mw.cacheHeaders(public: true, maxAge: 3600, etag: true),
]);
```

`Mw.cacheHeaders(...)` menuliskan alias
`'cache.headers:public;max_age=3600;etag'`.

Opsinya sama dengan Laravel (`public`, `private`, `max_age`, `s_maxage`,
`must_revalidate`, `no_cache`, `no_store`, `immutable`, `etag`,
`last_modified=<waktu unix atau tanggal>`, ...) dan header-nya keluar
seperti yang ditulis Laravel (`Cache-Control: max-age=3600, public`;
`private` ditambahkan bila tidak ada `public`, `private`, maupun
`s_maxage`). `etag` meng-hash body (MD5; Laravel memakai xxh128, jadi
nilainya berbeda tetapi perilakunya sama). `If-None-Match` dicocokkan secara
persis, lemah (`W/`), dari sebuah list, atau dengan `*`; `If-Modified-Since`
hanya dipakai tanpa header itu.

`CompressResponseMiddleware` meng-gzip body minimal 1 KB bertipe teks, JSON,
XML, SVG, atau JavaScript untuk client yang mengirim `Accept-Encoding: gzip`
(JSON biasanya menyusut 70–90%), memasang `Vary: Accept-Encoding`, dan
mengubah `ETag` kuat menjadi lemah. `304` dari `cache.headers` mendapat `Vary`
dan `ETag` lemah yang sama dengan `200` yang dikompresi, sehingga cache bisa
memperbarui salinannya; `304` yang dibuat sendiri oleh handler dikirim apa
adanya. Stream dibiarkan. Body 1 MiB atau lebih (`offloadAbove`) dikompresi di
isolate worker `Concurrency`, sehingga request lain di isolate itu tidak
menunggunya (4 sampai 24 ms per MiB pada level default, makin lama bila isi
body makin sedikit berulang); `offloadAbove: null` membuat setiap body tetap
di event loop. Body besar menunggu worker paling lama 2 detik
(`HTTP_COMPRESS_OFFLOAD_WAIT`, atau `offloadWait` pada middleware). Bila semua
worker tetap sibuk selama itu, atau `Concurrency.maxQueue` yang dibatasi
menolaknya, body dikirim tanpa kompresi: mengompresinya di event loop akan
menahan semua request lain justru saat server sedang sibuk. Bila pool gagal
(dimatikan, atau kehilangan worker), body dikompresi di event loop. Pool
setiap isolate menjalankan sampai `Concurrency.maxWorkers` worker, sehingga
`serve --isolates=N` bisa menjalankan N kali sebanyak itu. Di belakang proxy
yang sudah mengompresi (`encode` di Caddy, `gzip` di nginx), jangan pakai
middleware ini.

```dart
.withMiddleware((middleware) {
  middleware.use(const [CompressResponseMiddleware()]);
})
```

## Streaming array JSON besar
<!-- sha256:afa1d0948348 -->

`Response.streamJson` adalah `response()->streamJson()` dari Laravel: item
sebuah stream dikirim sebagai satu array JSON, di-encode begitu tiba,
sehingga laporan ribuan baris tidak pernah ditahan utuh di isolate.
Byte-nya persis yang ditulis `Response.json` untuk list yang sudah
dikumpulkan, jadi klien tidak perlu berubah; `wrap: 'data'` menaruh array di
bawah sebuah key (`{"data":[...]}`) dan `phpCompatible: true` menulis byte
`json_encode()` PHP. `QueryBuilder.streamJson()` melakukan hal yang sama
langsung dari query, tanpa membangun model: baris dibaca per halaman
`chunk` (500) seperti `lazy()`, jadi beri `orderBy` pada query.

```dart
router.get(
  '/users/export',
  (request) => Response.streamJson(
    DB.table('users').select(['id', 'name', 'email']).orderBy('id').lazy(),
    wrap: 'data',
  ),
);

// Array tanpa pembungkus, dari query builder. Sebutkan kolomnya: DB.table
// tidak mengenal kolom tersembunyi milik model, misalnya password.
router.get(
  '/users/export',
  (request) => Response.stream(
    DB.table('users').select(['id', 'name', 'email']).orderBy('id').streamJson(),
    contentType: 'application/json',
  ),
);
```

Streaming membatasi memori, bukan CPU: baris tetap di-decode dan di-encode
(1.000 baris × 40 kolom memakan 30 ms saat di-stream, dibanding 23 ms untuk
`get()` plus `Response.json`, AOT, SQLite). Gunakan untuk response yang
terlalu besar untuk ditahan, atau yang perlu mulai dibaca klien sebelum
query halaman terakhir berjalan; gunakan paginasi bila memungkinkan.

### Jawaban besar dan klien yang lambat
<!-- sha256:811fd4d11396 -->

`Response.text`, `Response.html`, dan `Response.json` membuat seluruh body lebih
dulu, dan body itu tetap di memori sampai kliennya membaca byte terakhir. Untuk
beberapa kilobyte tidak terasa. 200 klien yang membaca jawaban 8 MB dengan lambat
menahan 1,8 GB di `dart:io` dan 668 MB di engine native, dan selama 200 body itu
dibuat, request lain di isolate yang sama menunggu sampai 2,9 detik.

Kirim yang besar sepotong demi sepotong: `Response.stream` atau
`Response.streamJson` untuk yang dibuat bagi request itu, `Response.file` atau
sebuah [disk](#file) untuk yang tersimpan. Keduanya hanya membaca secepat
kliennya. Proxy yang mem-buffer jawaban (nginx begitu) mengambil alih klien yang
lambat dari aplikasi, selama jawabannya muat di buffer proxy.

## Server-sent events dan WebSocket
<!-- sha256:d507f4bb899b -->

`Response.sse` adalah `response()->eventStream()` dari Laravel: setiap item
stream dikirim begitu dihasilkan. Nilai biasa menjadi event `update` (JSON,
kecuali berupa string atau angka), dan `SseEvent` menetapkan nama event,
`id`, dan `retry`. Saat stream berakhir, `</stream>` dikirim seperti di
Laravel, atau berikan `endStreamWith: null` agar tidak mengirim apa pun.

```dart
router.get('/api/orders/{id}/status', (request) {
  final id = request.param<int>('id');
  return Response.sse(
    Stream<void>.periodic(2.seconds)
        .asyncMap((_) async => (await Order.find(id))?.toJson())
        .take(30),
  );
});
```

Frame-nya sama dengan Laravel (`event: update`, `data: ...`), jadi client
yang ditulis untuk salah satu backend bekerja dengan keduanya. Selain itu:

- Komentar `: keep-alive` dikirim setiap 15 detik selama stream diam
  (`heartbeat:`), agar proxy tetap membuka koneksi. Penulisan itu juga cara
  mendeteksi tab yang sudah ditutup, karena TCP tidak melaporkan apa pun pada
  koneksi yang diam. Stream sumber kemudian dibatalkan.
- `x-accel-buffering: no` dan penulisan tanpa buffer mencegah nginx dan
  `dart:io` menahan event.
- Saat shutdown (SIGTERM, `ServerEngine.stop`), stream yang terbuka
  diakhiri dengan event penutupnya alih-alih menahan shutdown sampai
  timeout, dan `EventSource` tersambung ulang ke instance lain. Baca
  `request.header('last-event-id')` untuk melanjutkan dari `id` terakhir yang
  diterimanya.
- Client yang berhenti membaca (tab yang di-pause, ponsel di jaringan buruk)
  tidak diantrekan tanpa batas: sumber dibaca secepat ia menghasilkan, dan
  begitu lebih dari `maxBufferedBytes` (1 MiB) menunggu client dan tidak
  berkurang selama seperempat detik, stream diakhiri dengan `retry: 1000`
  alih-alih event penutupnya dan sumber dibatalkan, sehingga `EventSource`
  tersambung ulang sedetik kemudian. Yang masih menunggu dibuang: client
  menerima sisa event yang sedang diambilnya, lalu `retry: 1000`. Kalau tidak
  boleh ada event yang terlewat, beri setiap event sebuah `id` dan lanjutkan
  dari `last-event-id`. Client yang setelah itu tidak mengambil apa pun selama
  30 detik kehilangan koneksinya (dengan `core` dari engine native, selama
  `HTTP_NATIVE_SEND_TIMEOUT`, atau tanpa itu selama `HTTP_SEND_TIMEOUT`, 300
  detik). Satu event yang lebih besar dari batas itu
  tetap sampai ke client yang membaca, begitu juga beberapa yang dikirim
  sekaligus; stream berlanjut kalau setiap penulisan selesai dalam
  seperempat detik itu, jadi kirim data besar dalam beberapa event. Lewat
  empat kali `maxBufferedBytes`, stream langsung diakhiri: perhitungkan
  memori sebanyak itu untuk client yang tertinggal. Beri
  `maxBufferedBytes: null` untuk mem-pause sumber selama client tertinggal,
  untuk generator yang menghormati pause.
- Pada `dart:io` di Linux, client yang tidak mengonfirmasi apa pun dari yang
  dikirim selama [`HTTP_SEND_TIMEOUT`](configuration.md) (300 detik)
  kehilangan koneksinya, dan sumbernya dibatalkan. Waktunya dihitung sejak
  kiriman pertama yang tidak dikonfirmasi. Untuk ponsel yang tidak terjangkau,
  itu event atau komentar `: keep-alive` berikutnya, paling lama 15 detik
  setelah ponsel itu hilang; `EventSource` tersambung ulang. Dengan
  `heartbeat: null` dan sumber yang diam tidak ada yang dikirim, dan tidak ada
  yang diputus. Client yang sistemnya masih mengonfirmasi apa yang tiba,
  misalnya tab di latar belakang, tetap tersambung.

`router.ws` meng-upgrade koneksi menjadi WebSocket setelah middleware route
lolos. `auth`, `throttle`, dan parameter route bekerja seperti di route mana
pun, dan handler berjalan di scope request, jadi `Auth.user()` bisa dipakai
di sana:

```dart
router
    .ws('/ws/rooms/{room}', (socket, request) async {
      final room = request.param<String>('room');
      socket.add(jsonEncode({'joined': room, 'user': await Auth.id()}));
      socket.listen((message) => socket.add('echo: $message'));
    })
    .middleware([
      Mw.auth(['token']),
    ]);
```

Request HTTP biasa ke path itu mendapat `426 Upgrade Required`. Saat
shutdown, socket yang terbuka ditutup dengan `1001` (going away). Ini
WebSocket mentah; Laravel Echo terhubung melalui
[Broadcasting](broadcasting.md). permessage-deflate mati kecuali rute
memintanya dengan `router.ws(path, handler, compress: true)`; client yang
menawarkannya tetap terhubung tanpa kompresi. Kompresi menyimpan state
zlib per koneksi, dan pesan terkompresi yang kecil bisa mengembang sampai
`maxPayloadBytes` rutenya: nyalakan untuk client yang dikenal dan
mengirim teks besar yang berulang, bukan untuk endpoint publik. Tawaran
yang menyebut ukuran window di luar yang diizinkan RFC 7692 (8 sampai 15),
atau yang memuat tanda kutip atau backslash di mana pun (client tidak
mengutip parameter ini), ditolak, dan client itu terhubung tanpa kompresi.

Server hanya tahu client pergi selama ada yang mendengarkan socket-nya.
Dengarkan sebelum handler kembali, atau paling lambat 5 detik sesudahnya:
handler boleh kembali lalu mendengarkan begitu persiapannya selesai. Bila
5 detik sesudah handler kembali belum ada yang mendengarkan, server
mendengarkan sendiri dan membuang yang dikirim client, sehingga close atau
kepergian client tetap mengakhiri sesi. Yang sudah dikirim client
sebelumnya dan belum dibaca siapa pun ikut dibuang saat itu. `listen`
sesudah itu mengambil alih pembacaan dan menerima yang tiba sejak saat
itu; sesudah client menutup, ia hanya menerima akhirnya.

Selama belum ada yang mendengarkan, server tetap membaca client dan
menahan yang dikirimnya, berurutan, untuk pendengar yang akan datang:
sampai 64 KiB (atau `maxPayloadBytes` rute, bila lebih kecil) ditambah
satu pesan atau 64 KiB frame; sesudah itu server berhenti mengurai. Sisa
yang terakhir dibacanya dari koneksi menunggu tanpa diurai (satu kali
baca, yang bisa sebesar yang diizinkan penyangga terima sistem), dan TCP
menahan client. Jadi handler yang menunggu
`socket.done` tanpa mendengarkan, atau yang menulis dalam loop selama
`socket.readyState == WebSocket.open`, tetap tahu client menutup atau
pergi: 5 detik sesudahnya sesi berakhir, `socket.closeCode` berisi kode
client (1006 bila client pergi tanpa close), dan yang tertahan dibuang.
Bila yang tertahan sudah penuh dan 5 detik belum ada yang mendengarkan,
server sendiri mengakhiri sesi dengan `1008` dan mencatat peringatan
beserta path-nya: handler yang tidak pernah membaca tidak bisa memegang
sesi, apa pun yang dikirim client. Kode penutupnya bergantung pada letak
close client saat server berhenti: di dalam yang sudah diurai, kode
client; sesudahnya (di sisa bacaan atau masih di TCP), `1008`. PING di
sana baru dijawab setelah yang di depannya dibaca. `listen` sesudah itu
hanya menerima akhirnya. Dengarkan bila bisa, dengan
`socket.listen((_) {})` bila pesannya
tidak penting.

Setiap frame yang dikirim client diperiksa begitu tiba, entah handler
membaca atau tidak: frame yang ditolak RFC 6455 (tanpa mask, opcode atau
bit cadangan, frame kendali yang terfragmentasi atau lebih dari 125 byte,
kode close yang tidak boleh dikirim client) menutup koneksi dengan `1002`,
dan alasan close yang bukan UTF-8 dengan `1007`.

Begitu ada yang mendengarkan, tidak ada yang dibuang: pendengar yang
menjeda (`await for` yang lama mengerjakan tiap pesan) menerima semua pesan
lalu close-nya saat ia membaca lagi, berapa pun lamanya; pendengar yang
tidak pernah membaca lagi mempertahankan sesinya, seperti pembaca yang
macet selama ini, beserta yang tertahan untuknya (batas di atas, termasuk
satu kali baca) sampai ia membaca lagi atau membatalkan: selama server
menahan client, server tidak melihat client pergi. Pesan terfragmentasi yang masih tiba saat server menahan
client (lebih dari batas di atas menunggu) tetap menjalankan
`assembleTimeout`-nya. Sesudah handler membatalkan langganannya tetapi
mempertahankan socket, kiriman client dibaca lalu dibuang (frame-nya tetap
diperiksa): yang dikirim handler tetap keluar seperti biasa, dan close atau
kepergian client langsung mengakhiri sesi. Close dari client dijawab
dengan kodenya sebelum koneksi berakhir, juga bila akhir stream-nya datang
bersamaan.

Bila server menutup socket (`close()`), pesan yang belum dibaca handler
dibuang begitu close itu mengakhiri sesi (`done`-nya selesai), juga bila
handler melanjutkan pembacaan sesudahnya (handler yang melanjutkan
sebelum itu, pada giliran yang sama dengan `close()`-nya, masih
menerimanya), dan
`closeCode` tetap null kecuali close dari client sudah terbaca sebelumnya;
koneksi yang berakhir sesudah itu tidak mengubahnya menjadi `1006`. Begitu
sesi berakhir (`done`-nya selesai), apa pun caranya, tidak ada yang tetap
ditahan untuknya, dan koneksinya dihancurkan paling lambat satu detik
sesudahnya. Sejak server mulai menutup (`close()`, client lambat, server
berhenti), client dibaca paling banyak 4 MiB lagi, kira-kira yang bisa
sedang di jalan. Sesudah itu server berhenti membacanya: yang menunggu
dikirim dan frame close tetap keluar. Yang menunggu itu dibuang begitu
client tidak mengambil satu frame pun darinya selama 5 detik, dan paling
lambat 30 detik sesudah close, jadi client yang membaca terlambat tetapi
terus-menerus tetap menerimanya. Koneksinya berakhir paling lambat 11 detik
sesudah close atau sesudah frame terakhir yang diambil client, dan paling
lambat 36 detik sesudah close.

Apa yang menunggu dikirim di WebSocket dihitung. Client yang membaca lebih
lambat daripada server menulis membuat `dart:io` mengantrekan setiap frame
di memori; begitu lebih dari `maxBufferedBytes` (4 MiB) menunggu, antrean
dibuang dan socket ditutup dengan `1008` (`slowClientCode:`), lalu client
tersambung ulang. Frame yang ditambahkan setelah socket mulai ditutup
dibuang alih-alih melempar error. `realtime_slow_clients_total`
(`transport`: `websocket`, `sse`) menghitung client ini di `/metrics`.

Keduanya butuh koneksi sungguhan. `TestClient` mengumpulkan respons secara
utuh, jadi uji `Response.sse` yang berhingga dengannya, dan uji WebSocket
dengan `ServerEngine` di port 0 dan `WebSocket.connect`.

### Broadcast ke semua isolate
<!-- sha256:04bde71c1db0 -->

Dengan beberapa isolate, socket seorang user dipegang salah satunya,
sementara request yang membawa kabar untuk user itu bisa berjalan di isolate
lain. `Broadcast` menerbitkan pesan ke sebuah channel dan setiap isolate
mengantarkannya ke listener miliknya sendiri, melalui coordinator, tanpa
Redis:

```dart
router.ws(
  '/ws/orders/{id}',
  (socket, request) =>
      Broadcast.pipe(socket, ['orders.${request.param<int>('id')}']),
);

// Di mana saja: controller, job, listener.
await Broadcast.publish('orders.7', {'status': 'shipped'});
```

`pipe` meneruskan sebuah channel ke socket sampai socket ditutup.
`subscribe` memberikan pesannya sebagai stream, untuk SSE atau keperluan
lain:

```dart
router.get('/orders/{id}/events', (request) async {
  final id = request.param<int>('id');
  final updates = await Broadcast.subscribe('orders.$id');
  return Response.sse(updates.messages);
});
```

Pesan berupa string, atau apa pun selain itu sebagai JSON. Pesan hanya
sampai ke isolate yang punya listener di channel itu, sesuai urutan
terbitnya, dan tidak disimpan: listener menerima apa yang diterbitkan
setelah `subscribe` selesai. Pesan tetap di satu server; untuk beberapa
mesin, terbitkan lewat sesuatu yang dipakai bersama, seperti tabel database
atau queue.

Untuk client Laravel Echo, event dikirim melalui protokol Pusher
([Broadcasting](broadcasting.md)), yang berjalan di atas channel-channel
ini.

### State channel
<!-- sha256:e7bbd607e49b -->

Tampilan live (leaderboard, dashboard, sesi permainan) punya state yang
berubah sebagian demi sebagian. Menerbitkan seluruhnya ke setiap stream
yang terbuka di setiap tick mengirim ulang event yang tidak berubah ke
setiap client, dan client yang tersambung di tengah sesi tidak melihat apa
pun sampai perubahan berikutnya. `SseStateChannel` berada di antara state
dan stream-streamnya:

<!-- include: packages/daravel/test/http/sse_state_channel_test.dart#sse-state-channel -->
```dart
final session = SseStateChannel(
  throttle: {'leaderboard': const Duration(seconds: 10)},
);

// The game loop, every tick: the whole state.
void tick(String leaderboardHtml, String phase) => session.publish([
  SseEvent(leaderboardHtml, event: 'leaderboard'),
  SseEvent({'phase': phase}, event: 'state'),
]);

void sessionRoutes(Router router) {
  router.get(
    '/sessions/42/events',
    (request) => Response.sse(session.subscribe(), endStreamWith: null),
  );
}
```
<!-- /include -->

- Subscriber menerima frame terakhir dari setiap nama event lebih dulu,
  sesuai urutan nama itu pertama kali muncul, lalu hanya event yang
  frame-nya berubah.
- `publish` menerima seluruh state sesering state itu dihitung. Event yang
  sama dengan event terakhir yang dikirim dengan namanya tidak dikirim ke
  mana pun. Berikan `changeKey:` pada channel untuk membandingkan hal lain,
  misalnya data tanpa field yang selalu berubah:
  `SseStateChannel(changeKey: (event) => (event.event, phaseOf(event)))`.
  Kunci itu dibandingkan dengan `==`, jadi kembalikan
  string atau record, bukan map. Nama yang diberikan dua kali dalam satu
  `publish` memakai yang terakhir. Seluruh daftar diperiksa dan di-encode
  sebelum ada yang berubah, jadi `publish` yang melempar error (event tanpa
  nama, data yang tidak bisa di-encode) membiarkan state seperti semula.
  Data yang diubah setelah `publish` tidak mengubah apa yang dikirim.
- Yang diterima subscriber dan `snapshot` adalah data seperti saat
  diterbitkan: string atau angka apa adanya, selain itu sebagai JSON-nya,
  di-decode dan tidak bisa diubah (objek dengan `toJson()` datang sebagai
  map-nya).
- `publish` dari dalam listener sebuah subscriber dikirim setelah
  `publish` yang sedang berjalan sampai ke setiap subscriber, jadi semuanya
  melihat urutan yang sama. `publish` itu tetap diperiksa dan di-encode
  saat itu juga, dan error-nya dilempar ke listener yang memanggilnya.
  Setelah 1.000 `publish` berturut-turut (listener yang selalu menerbitkan
  lagi), sisanya dikirim di giliran event loop berikutnya, supaya pekerjaan
  lain bisa berjalan. `publish` untuk nama yang sudah menunggu
  menggabungkan semua yang menunggu sejak itu menjadi satu batch, berisi
  perubahan terakhir dari setiap nama. Subscriber bisa melewatkan state di
  antaranya, tetapi begitu seluruh batch terkirim tidak pernah memegang
  state yang tidak pernah ada, dan paling banyak satu batch per nama yang
  menunggu, selama apa pun listener
  terus menerbitkan. Listener juga boleh memanggil `close()` pada channel:
  `publish` yang sedang berjalan tetap sampai ke semua subscriber.
- `close()` tidak menghilangkan `publish` yang sudah kembali: yang masih
  menunggu dikirim lebih dulu, berurutan, sebagai perubahan terakhir dari
  setiap nama, dan setiap `publish` dari luar sesudah `close()` melempar
  error (yang dari listener dibuang). Perubahan yang menunggu periode
  throttle-nya dibuang. Satu batch menjadi state seluruhnya atau tidak
  sama sekali: bila salah satu event-nya melempar error, tidak ada yang
  dicatat atau dikirim. Error dari `publish` yang menunggu masuk ke zone
  (request, job) tempat `publish` itu dipanggil.
- Event yang namanya ada di `throttle:` dikirim paling banyak sekali per
  periodenya selama ada subscriber. Perubahan di dalam periode itu menunggu,
  dan hanya yang terakhir dikirim di akhir periode. Event lain langsung
  dikirim. Saat subscriber terakhir pergi, yang menunggu menjadi state dan
  throttle dimulai dari awal. Throttle membaca `Clock.now()`, jadi test bisa
  memakai `Clock.travel()`.
- Setiap frame di-encode sekali, dan byte yang sama ditulis ke setiap
  stream. Dengan 1.800 stream dan state empat event yang diterbitkan setiap
  detik, satu tick memakan sekitar 0,55 ms, bukan 24 ms, di satu core, dan
  0,39 MB frame, bukan 2,5 MB (`dart run bin/sse_fanout.dart` di `bench/`).

Client yang berhenti membaca hanya memakan satu frame per nama event.
Dengan `maxBufferedBytes` bawaan `Response.sse`, client itu diputus
kalau tetap tertinggal lebih dari 1 MiB, dan keluar dari channel. Kalau semua event sebuah channel
bersama-sama bisa lebih besar dari itu, beri `maxBufferedBytes` yang lebih
besar; kalau tidak, client di jaringan lambat diputus lagi setiap kali
tersambung ulang, oleh state yang pertama ia terima.
Dengan `maxBufferedBytes: null`,
channel menyimpan frame terakhir setiap nama untuknya, dan client itu
menerima state terkini saat membaca lagi, bukan setiap perubahan yang
terlewat. Tidak ada heartbeat yang ditambahkan di belakangnya selama ia
di-pause; heartbeat yang jatuh tempo saat itu dikirim ketika ia membaca
lagi, jadi idle timeout proxy tidak memutusnya. `close()` menyerahkan yang disimpan sebelum stream berakhir. Byte setiap frame dipakai bersama oleh semua stream dan tidak
bisa diubah.

Yang disimpan itu datang sebagai event sendiri-sendiri, yang terbaru dari
setiap nama, sesuai urutan nama itu terakhir berubah. Sampai yang terakhir
tiba, client yang menampilkan setiap event begitu datang bisa menampilkan
kombinasi yang tidak pernah ada: skor baru di samping fase lama. Urutannya
benar lagi setelah semuanya terkirim. Hal yang sama berlaku sesaat untuk
event-event pertama sebuah stream baru dan untuk `publish` yang mengubah
beberapa nama. `EventSource`, HTMX, dan client yang dihasilkan membaca satu
event setiap kali dan tidak punya tanda untuk akhir sebuah batch, jadi
satukan yang tidak boleh terlihat terpisah dalam satu event:
`SseEvent({'phase': phase, 'score': score}, event: 'state')`.

Sebuah channel hidup di satu isolate, dan dengan beberapa isolate setiap
isolate memegang client-nya sendiri. Beri setiap isolate channel-nya dan
state yang sama: hitung state itu di setiap isolate, atau terbitkan lewat
`Broadcast` (di atas) dan isi channel setiap isolate dari satu
subscription. Channel hanya menerima apa yang diterbitkan setelah
subscription itu, jadi terbitkan seluruh state di setiap tick, bukan hanya
yang berubah: channel tetap hanya mengirim perubahannya.

Jangan kompres event stream di proxy (`encode` milik Caddy, `gzip` milik
nginx). Kompresor menyimpan state untuk setiap koneksi yang terbuka, yang
dalam satu uji beban memakan sekitar 550 KB memori per stream di proxy.
Yang menekan jumlah byte adalah hanya mengirim yang berubah.

## File
<!-- sha256:1b298de3d6a7 -->

```dart
return Response.download('storage/report.xlsx', name: 'Report.xlsx');
return Response.download(tmp, deleteFileAfterSend: true);
return Response.file('storage/manual.pdf', request: request);

return Storage.download('reports/q3.pdf', request: request);
return Storage.disk('s3').response('videos/intro.mp4', request: request);
```

`download` menjawab sebagai attachment dan `file` menampilkan file di browser,
dengan tipe dari namanya, `ETag`, dan `Last-Modified`. Nama file yang bukan ASCII
biasa mendapat `filename*`, dan nama berisi path atau karakter kontrol adalah
error. File yang tidak ada menjadi 404.

Kirim `request` untuk `Range`: 206 untuk satu range, 416 jika melewati akhir file,
seperti yang dibutuhkan penampil PDF dan pemutar iOS, serta 304 untuk
`If-None-Match`. Request dengan beberapa range menerima file utuh, begitu juga
`If-Range` yang bukan `ETag`: tanggal tidak dapat membedakan dua versi dalam
detik yang sama. `etag` Anda sendiri di `headers:` menggantikan milik kami untuk
semua ini. `deleteFileAfterSend` menghapus file setelah terkirim dan tidak
menawarkan range, karena range kecil pertama dari penampil akan menghapusnya.
File lain yang sementara itu menggantikannya tidak dikirim dan tidak dihapus
sejauh terlihat dari ukuran dan waktunya, jadi tanpa jaminan: beri setiap request
nama file sendiri.

Disk membaca dari awal untuk mencapai sebuah range, yang di S3 berarti mengunduh
bagian sebelumnya. Jangan menyusun path `Response.file` dari input pengguna; disk
memeriksa path-nya sendiri.

Yang diperiksa adalah apakah path tetap berada di dalam disk, bukan di dalam
satu foldernya: `tenants/1/$name` dengan nama `../2/invoice.pdf` adalah file
milik tenant 2, dan disk lokal mengikuti symbolic link. Beri setiap tenant disk
sendiri, dengan foldernya sebagai root, bukan folder di disk bersama:

```dart
final disk = LocalDisk('tenant', 'storage/app/tenants/${tenant.id}');
return disk.response(name, request: request);
```

### Konten yang dibuat untuk request
<!-- sha256:ed45b058c031 -->

File yang tidak pernah ada di disk, dibuat untuk request ini, diunduh tanpa
ditulis lebih dulu:

```dart
return Response.downloadBytes(utf8.encode(plist), name: 'exam.seb');

return Response.streamDownload(            // streamDownload dari Laravel
  DB.table('orders').lazy().map((row) => utf8.encode(csvLine(row))),
  name: 'orders.csv',
);
```

Keduanya mengambil tipe dari nama (`text/csv`), atau
`application/octet-stream`, kecuali `contentType` menentukan lain, dan mengirim
`Content-Disposition` yang ditulis `contentDisposition(name)` (juga diekspor,
untuk respons yang disusun sendiri). `downloadBytes` menyimpan byte-nya.
`streamDownload` menulis stream selagi dihasilkan: klien yang pergi
membatalkannya, sehingga produsen `async*` berhenti di `yield` berikutnya, dan
request `HEAD` mendapat header tanpa memulainya.

`Response.pdf(bytes, filename: 'minutes.pdf')` menyajikan PDF yang dibuat
untuk request sebagai `application/pdf`, yang ditampilkan browser
(`inline: false` mengunduhnya). Daravel tidak membuat PDF-nya sendiri:
[PDF](pdf.md) menunjukkan cara-caranya, dan cara menyimpan dokumen yang
hash-nya dicatat.

## File statis
<!-- sha256:3f200b22f9f9 -->

Laravel menyerahkan `public/` ke web server. Aplikasi Daravel adalah web server
itu sendiri, jadi aplikasi menyajikan direktori tersebut sendiri:

```dart
Application.configure(basePath: basePath)
    .withStatic('public', prefix: '/assets')
```

```dart
Response.html('<link rel="stylesheet" href="${asset('neo.css')}">');
// <link rel="stylesheet" href="/assets/neo.css?v=1a2b3c4d5e6f">
```

`asset(path)` menambahkan 12 digit hex pertama dari SHA-256 file. Request yang
membawa versi terkini dijawab dengan
`Cache-Control: public, max-age=31536000, immutable`; tanpa versi, atau dengan
versi lama, dengan `public, max-age=300` (`maxAge:`). `ETag`, 304, dan range
berasal dari `Response.file`, dan `Content-Disposition` tidak dikirim. Tipe yang
diperiksa browser selalu tepat: `text/javascript`, `text/css`,
`application/wasm`, `image/svg+xml`, `font/woff2`, `font/woff`, `font/ttf`,
`font/otf` (`mimeTypeOf`).

Direktori dipindai saat boot dan request dijawab dengan mencari path-nya di antara
file yang ditemukan, sehingga tidak ada bagian URL yang sampai ke file system:
`..`, `%2e%2e`, `%2f`, dan backslash hanya gagal ditemukan. Dot file (`.env`,
`.git`, `.vite`) dan symbolic link dilewati; link `public/storage` dari
`storage:link` mengarah ke upload, yang disajikan oleh disk
(`Storage.response`). Direktori yang tidak ada membatalkan boot. Beberapa
pemanggilan `withStatic` menambah direktori; `asset` memakai direktori pertama
yang memiliki file tersebut, dan `prefix: '/'` menyajikan dari root tanpa
menutupi route Anda.

Itu kebalikan dari Laravel, di mana web server melihat `public/` lebih dulu dan
file selalu menang. Di sini `get('/{slug}', ...)` juga menjawab `/app.js`, di
mana pun route itu didaftarkan: jauhkan nama seperti itu dari parameternya
dengan `.where('slug', '[^.]+')`, dan file yang menjawab.

Untuk single page application yang hasil build-nya disajikan dari root,
`get('/{any}', page).where('any', '[^.]*')` memberikan halamannya untuk setiap path
tanpa titik, termasuk `/` dan `/users/42/edit`, dan membiarkan `/favicon.ico` serta
`/js/app.js` dijawab oleh file. Dengan `.*`, file di dalam folder tetap didahulukan
dari route itu, tetapi file di root tidak: parameter satu segmen didahulukan dari
file.

Dengan `APP_ENV=local` (atau `rescan: true`) file baru ditemukan tanpa restart dan
file yang diubah mendapat versi baru. Di production, file yang ditemukan saat boot
adalah semua yang ada: deploy, lalu restart. Hashing membaca setiap file sekali
saat boot (per isolate); `dartisan static:hash` di langkah deploy menulis
`public/.static-manifest.json` berisi versi, ukuran, dan waktu modifikasi setiap
file, dan boot kemudian tidak membaca file yang ukuran dan waktunya masih sama.

Dengan Vite, `Assets.vite('resources/js/app.js')` (`Vite::asset()` di Laravel)
membaca `public/build/manifest.json` (atau `.vite/manifest.json` dari Vite biasa)
dan menghasilkan `/assets/build/assets/app-4ed993c7.js`; `asset()` melakukan hal
yang sama untuk source yang tercantum di manifest. File hasil build dinamai
menurut hash-nya, sehingga selalu disajikan sebagai immutable. Entry yang tidak
ada di manifest melempar exception, seperti di Laravel.

## Error
<!-- sha256:150f9b2d1808 -->

Exception dirender exception handler dengan body dari Laravel. Dengan
`APP_DEBUG=false`, tidak ada detail internal yang bocor:

| Situasi | Status | `message` |
| :-- | :-- | :-- |
| Validasi gagal | 422 | error pertama + `(and N more errors)`, ditambah `errors` |
| Belum login | 401 | `Unauthenticated.` |
| Ditolak gate / policy | 403 | `This action is unauthorized.` |
| Route tidak dikenal | 404 | `The route api/x could not be found.` |
| `findOrFail` / `firstOrFail` | 404 | `No query results for model [App\Models\Post] 1` |
| Verb salah | 405 | `The DELETE method is not supported for route ... Supported methods: GET, HEAD.` |
| Body terlalu besar | 413 | `The POST data is too large.` |
| Terkena rate limit | 429 | `Too Many Attempts.` |
| `abort(404)` tanpa pesan | 404 | string kosong, seperti Laravel |
| Selain itu | 500 | `Server Error` |

Ini adalah pesan Laravel 10 sampai 13; `COMPAT_LARAVEL_VERSION=8` atau `9`
menjawab dengan pesan Laravel yang lebih lama ([Koeksistensi dengan
Laravel](laravel-coexistence.md#versi-laravel-yang-lebih-lama)).
Seperti di Laravel, setiap error kecuali 401 dan 422 ditulis pretty-print
(empat spasi, `/` tidak di-escape: `Handler::prepareJsonResponse`), sedangkan
body 401 `Unauthenticated.` dan 422 compact, sehingga client yang membandingkan
byte melihat body yang sama.

Handler yang menjawab dengan status di bawah 200 adalah kekeliruan: status
seperti itu tidak mengakhiri request, dan klien akan mengira jawaban berikutnya
di koneksi itu adalah jawaban untuk request ini. Daravel mengirim `500` dan
mencatat statusnya di log.

Daftarkan renderer sendiri dengan `withExceptions((e) =>
e.render<MyError>((error, request) => Response.json({...}, status: 409)))`.
Renderer boleh `async`: renderer bisa menulis baris audit atau membaca
terjemahan sebelum menjawab.

Error yang menjadi `500` dicatat di log beserta stack trace-nya. Bila error yang
sama (tipe, teks, dan tempatnya; angka di dalam teks hanya dibedakan bila berupa
status atau kode) datang lebih dari lima kali per detik, sisanya hanya dihitung:
satu baris per detik lalu menyebutkan berapa yang dilewati (`suppressed`) dan
membawa stack trace sekali per menit, supaya halaman yang gagal untuk semua orang
tidak memenuhi disk. Reporter (`e.report`) tetap menerima semuanya. Reporter
tidak pernah menentukan jawaban: yang melempar exception dicatat di log, dan
jawaban menunggu semua reporter bersama-sama paling lama tiga detik
(`e.reportTimeout`); laporan yang lebih lama diteruskan sesudah jawaban.

### Halaman error buatan sendiri
<!-- sha256:1de884a12030 -->

Renderer untuk `Object` menerima semua error, jadi renderer itu perlu tahu status
masing-masing:

<!-- include: packages/daravel_session/test/error_page_outage_test.dart#error-page -->
```dart
// In withExceptions((e) { ... }) of bootstrap/app.dart
e.render<Object>((error, request) {
  // JSON for a client of the API, back to the form, or to the login page.
  if (request.expectsJson ||
      error is ValidationException ||
      error is AuthenticationException) {
    return null;
  }
  // 503 with Retry-After for what is busy or gone, but not when something
  // is saved already.
  final (:status, :headers) = e.statusOf(error, request);
  // The store of the sessions may be what is down.
  final session = request.sessionOrNull;
  final notice = session == null || session.isUnavailable
      ? null
      : session.get<String>('notice');
  return Response.html(
    errorPage(status, notice),
    status: status,
    headers: headers,
  );
});
```
<!-- /include -->

- **Halaman error harus bergantung pada lebih sedikit hal daripada halaman yang
  digantikannya.** Selama Redis mati, session yang disimpan di sana tidak bisa
  dibaca, dan membacanya melempar error. Layout yang menampilkan pesan flash
  membaca session, jadi tanyakan `isUnavailable` lebih dulu
  ([Saat penyimpanannya mati](sessions.md#saat-penyimpanannya-mati)).
- **Ambil status dan header dari `e.statusOf`**: keduanya sama dengan jawaban
  bawaan Daravel. Header-nya berisi `Allow` dari `405`, apa yang diberikan ke
  `abort`, dan `Retry-After` saat pool database penuh, atau saat database, cache,
  atau penyimpanan session mati.
- **Jangan menjawab `503` berdasarkan tipe error-nya.**
  `DatabaseUnreachableException` yang sama menjadi `500` tanpa `Retry-After` bila
  terjadi setelah ada yang tersimpan, misalnya di `DB.afterCommit`: klien yang
  mengirim ulang request-nya akan menulis dua kali. Tipe error tidak
  menunjukkannya; `statusOf` tahu.

Bila renderer gagal, atau halaman yang direndernya, klien tetap mendapat jawaban
untuk error semula: status dan header-nya, sebagai JSON atau, untuk browser,
sebagai halaman HTML pendek yang hanya berisi statusnya (validasi yang gagal tetap
JSON, dan tamu tetap dikirim ke halaman login). Error kedua juga
dilaporkan dan dicatat di log (`The renderer of ... failed`, paling banyak sekali
per detik), dan tidak muncul di jawaban mana pun. Laravel melakukan hal yang sama
untuk view error-nya, kecuali dengan `APP_DEBUG=true`, saat yang ditampilkannya
error kedua; di sana, apa yang dilempar callback `render` menggantikan error
pertama.

Renderer tetap boleh menjawab dengan error lain dengan melemparnya: `abort(404)`
di renderer untuk exception Anda sendiri menjadi `404`. Itu berlaku untuk `abort`
dengan status apa pun, untuk validasi yang gagal, dan untuk setiap `HttpException`
di bawah 500.

### Halaman error debug
<!-- sha256:634d1f567a05 -->

Dengan `APP_DEBUG=true` (tidak pernah di production: boot menolaknya
dengan `APP_ENV=production`), exception yang bukan exception HTTP
mendapat halaman error, seperti Ignition di Laravel. Browser (`Accept` menyebut
`text/html`, dan JSON bukan yang paling diinginkannya menurut `q` lalu urutan)
melihat:

- exception dan pesannya, serta frame stack trace, frame aplikasi
  dipisahkan dari frame framework, masing-masing dengan 15 baris source di
  sekitar barisnya (frame aplikasi pertama terbuka);
- request: method, URL, header, dan route (nama, path, action,
  parameter); `authorization`, `cookie`, `x-api-key`, dan setiap nama
  sensitif lain ditampilkan sebagai `***`, begitu pula nilai sensitif di
  query string dan parameter route yang namanya seperti rahasia
  (`{token}`): di path dan URL, segmen atau nilai query yang sama dengan
  rahasia itu disamarkan seluruhnya, dan sebagian segmen hanya bila
  rahasianya 6 karakter atau lebih, agar rahasia pendek tidak menutupi
  id, port, atau `api`;
- query yang dijalankan request (100 pertama), beserta tipe dan ukuran
  setiap binding (`string(12)`, `int`), tidak pernah nilainya, karena
  password atau token bisa menjadi salah satunya; serta waktu dan
  koneksinya;
- aplikasi: `APP_NAME`, `APP_ENV`, versi Daravel, Dart, dan sistem (tanpa
  setelan lain dan tanpa nilai environment);
- solusi (lihat di bawah);
- **Copy as Markdown**: laporan yang sama dalam Markdown, untuk issue atau
  asisten.

Client JSON tetap mendapat key yang sudah ada (`message` tetap `Server
Error`, dengan `exception`, `error`, dan `trace`) dan juga mendapat `file`
dan `line` (dari frame aplikasi pertama) serta `frames`, masing-masing
berupa lokasi (`file`, `line`, `column`, `member`, `application`) tanpa
source-nya. Source, request, query, dan solusi hanya ada di halaman,
seperti di Laravel, karena body JSON sering berakhir di log klien API;
tidak ada yang dibaca untuknya. Error HTTP (404,
403, 422, ...) tetap memakai response-nya sendiri, kecuali untuk request
yang tidak dijawab route mana pun (lihat di bawah). Halaman paling besar
256 KiB: laporan yang lebih besar dipangkas. Halaman dikirim dengan
`cache-control: no-store` dan Content-Security-Policy yang hanya
menjalankan script miliknya sendiri (disebut lewat hash-nya) serta tidak
mengizinkan `<base>`, pengiriman form, atau framing; tautan `docs` sebuah
solusi hanya menjadi tautan bila `http:` atau `https:`. Executable hasil kompilasi
(`dart compile exe`) biasanya tidak punya source untuk dibaca, jadi
frame-nya tampil tanpa excerpt.

Request yang tidak dijawab route mana pun diberi tahu apa yang seharusnya
berhasil. Sebuah 404 menyebut paling banyak tiga path terdekat beserta
route-nya: ada segmen yang salah ketik, kurang atau lebih satu segmen di
salah satu ujung (`/api` yang terlupa), domain yang lain, atau constraint yang tidak
dipenuhi path itu. Sebuah 405 menyebut method yang tersedia dan route yang
memilikinya. Browser mendapatkannya di halaman error, dengan status dan
header `Allow` yang sama; client JSON mendapatkannya sebagai `solutions` di
samping `message` yang selalu ada:

```json
{
    "message": "The route usres could not be found.",
    "solutions": [
        {
            "title": "Did you mean /users?",
            "description": "The nearest routes: GET|HEAD /users (users.index), POST /users (users.store).",
            "command": "dartisan route:list"
        }
    ]
}
```

Renderer yang Anda daftarkan untuk exception itu tetap didahulukan, dan 404
yang dilempar handler (`abort(404)`, `findOrFail`) tetap memakai body-nya.
Tanpa `APP_DEBUG` tidak ada route yang dicari atau disebut, dan dengan
`APP_ENV=production` tidak pernah, juga dengan
`APP_ALLOW_DEBUG_IN_PRODUCTION=true`. Dengan `APP_ENV=testing` juga tidak:
sebuah test mendapat body yang dikirim production.

Solusi adalah perbaikan yang ditampilkan di halaman: exception bisa
menyebut solusinya sendiri (`implements ProvidesSolution`), provider yang
didaftarkan untuk suatu tipe menambah solusi lain, dan yang sudah bawaan
adalah solusi untuk binding container yang tidak ada (tempat
mendaftarkannya), tabel yang tidak ada (`dartisan migrate`), dan `APP_KEY`
yang belum diisi (`dartisan key:generate`) atau tidak bisa dipakai:

```dart
.withExceptions((e) => e.solution<PaymentDeclined>(
  (error, request) => [
    Solution(
      'Use a test card',
      description: 'The sandbox declines real card numbers.',
      docs: Uri.parse('https://example.com/testing-cards'),
    ),
  ],
))
```

`e.sourceLocator` membaca source (`PackageSourceLocator`, file dan package
dari program yang berjalan). Tanpa `APP_DEBUG` semua ini tidak dibuat:
body-nya `{"message": "Server Error"}`, tidak ada source yang dibaca, dan
tidak ada query yang disimpan.

Terminal juga membantu dengan `APP_DEBUG=true`: di atas stack trace exception
yang tidak ditangani sebuah request, channel `console` dan `stderr` mencetak
frame pertama milik aplikasi beserta baris source-nya, dan perintah dari solusi
bawaan:

```text
2026-12-29T12:52:16.944Z [ERROR] Unhandled exception while handling GET /notes {"request_id":"..."}
  error: ConfigException: APP_KEY is not set; Crypt needs it. Run `dartisan key:generate`.
  at lib/app/http/controllers/note_controller.dart:18
      return Crypt.encryptString(note.body);
  run: dartisan key:generate
#0      ...
```

Channel `json` dan channel file menulis yang selalu mereka tulis.

## Padanan Laravel
<!-- sha256:6e14ad417c97 -->

Bagian lain dari Laravel yang ikut didukung, beserta API yang bisa dicari di pub.dev.

| Laravel | Daravel | API | Catatan |
| :-- | :-- | :-- | :-- |
| `$request->replace([...])` | `request.replace({...})` | `Request.replace` |  |
| `$request->float('price') / ->string('name')` | `await request.float('price') / .string('name')` | `Request.float` |  |
| `$request->bearerToken()` | `request.bearerToken()` | `Request.bearerToken` |  |
| `$request->expectsJson()` | `request.expectsJson` | `Request.expectsJson` |  |
| `$request->getRealMethod()` | `request.originalMethod` | `Request.originalMethod` |  |
| `back()` | `Response.back(request)` | `Response.back` |  |
| `<input name="_method"> / X-HTTP-Method-Override` | aktif secara default; middleware.methodOverride = false | `MethodOverrideMiddleware` |  |
| `->additional([...])` | `.additional({...})` | `JsonResource.additional` |  |
| `$this->when($cond, $value) / whenLoaded('posts')` | `when(cond, value) / whenLoaded('posts')` | `JsonResource.whenLoaded` |  |
| `public function with($request)` | `Map<String, Object?> withMeta(Request? request)` | `JsonResource.withMeta` | `with` adalah kata yang dicadangkan di Dart. |
