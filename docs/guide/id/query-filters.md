<!-- source: query-filters.md -->
<!-- sha256:3b370100bd47 -->
# Query filter

`daravel_teorion` mengubah query string sebuah listing menjadi filter, eager
load, count, sort, dan pagination, dalam whitelist yang Anda deklarasikan
sekali per model. Paket ini adalah port dari
[laravel-teorion](https://packagist.org/packages/teoprayoga/laravel-teorion)
dengan format request yang sama, sehingga satu client bisa dipakai untuk API
Laravel maupun Daravel.

```bash
dart pub add daravel_teorion
dartisan make:query-filter Post
```

```dart
// lib/app/query_filters/post_query_filter.dart
final class PostQueryFilter extends QueryFilter<Post> {
  @override
  Map<String, Filter> get filters => {
    'search': Filter.multiLike(['title', 'body']).alias('q'),
    'status': Filter.enum_('status', PostStatus.values),
    'is_active': Filter.boolean().withDefault(true),
    'author_id': Filter.exact(),
    'has_comments': Filter.has('comments'),
  };

  @override
  List<String> get allowedScopes => ['published', 'popular'];

  @override
  List<String> get allowedWiths => ['author', 'tags'];

  @override
  List<String> get allowedWithCounts => ['comments'];

  @override
  List<String> get allowedSorts => ['created_at', 'title', 'views'];

  @override
  List<String> get defaultSort => ['-created_at'];
}
```

`make:query-filter` mendaftarkannya di `bootstrap/query_filters.dart`;
berikan map itu ke aplikasi, dan controller cukup satu baris:

```dart
Application.configure(basePath: basePath).withQueryFilters(queryFilters)

router.get('/posts', (request) => Post.query().filterAndPaginate(request));
router.get(
  '/posts/{id}',
  (request) => Post.query().findFiltered(request, request.param<String>('id')),
);
```

Model juga bisa menyebut filternya sendiri (`with Filterable<Post>` dan
`newQueryFilter()`), dan setiap pemanggilan bisa memberikan filter:
`filterAndPaginate(request, AdminPostQueryFilter())`. Panggil juga
`withQueryFilters({})`: itulah yang membaca setting `TEORION_*`.
`filter(request)` mengembalikan query, untuk dilanjutkan dengan `.where(...)`,
`.get()`, atau `.first()`. `findFiltered` mencari id yang bukan angka di kolom
`uuid`; untuk key teks lain, pakai `filter(request)` dan `where`.

## Request
<!-- sha256:71176718b55b -->

| Parameter | Contoh | Efek |
| :-- | :-- | :-- |
| Filter yang dideklarasikan | `?q=dart&status=published` | Diterapkan bila ada (atau dengan default-nya) |
| `scopes[]` | `?scopes[]=published` | Scope model, diberi seluruh request |
| `scopes[N]` | `?scopes[0][name]=byAuthor&scopes[0][params][author_id]=3` | Scope, hanya diberi parameternya sendiri |
| `withs[]` | `?withs[]=author&withs[]=tags` | Eager load (setiap path harus terdaftar di `allowedWiths`) |
| `withs[]` dengan kolom | `?withs[]=author:id,name` | Hanya kolom-kolom itu, bila `allowedWithColumns` mendaftarnya |
| `withCounts[]` | `?withCounts[]=comments` | `comments_count`, bila `allowedWithCounts` mendaftar relasinya |
| `withAggregates` | `?withAggregates[comments][sum][]=score` | `comments_sum_score` (juga `avg`, `min`, `max`, `count`), bila `allowedAggregates` mendaftarnya: `{'comments': {'sum': ['score'], 'count': []}}` |
| `sort` | `?sort=-created_at,title` | `-` untuk menurun |
| `order[N]`, `order_by` | `?order[0][by]=title&order[0][direction]=desc`, `?order_by=title&order_direction=desc` | Format lama |
| `order_null_bottoms[]` | `?order_null_bottoms[]=published_at` | Baris yang nilainya NULL di kolom itu berada di akhir, apa pun sort lainnya; tidak bisa dengan `pagination=cursor` |
| `is_paginate`, `per_page` | `?is_paginate=1&per_page=20` | Satu halaman (`LengthAwarePaginator`), bukan semua baris |
| `pagination=cursor`, `cursor` | `?pagination=cursor&per_page=20` | `CursorPaginator` |
| `max_results` | `?max_results=5` | Paling banyak sejumlah itu, tanpa paging |
| `with_trashed`, `only_trashed` | `?with_trashed=1` | Pada model yang memakai soft delete |
| `visibles[]`, `hiddens[]` | `?hiddens[]=email` | Menyembunyikan atribut, atau menampilkan atribut tersembunyi yang Anda daftar di `allowedVisibles` |

Tanpa `is_paginate` atau `pagination`, semua baris yang cocok dikembalikan,
seperti di laravel-teorion, kecuali request berisi `per_page` atau `max_results`:
maka paling banyak sejumlah itu. Bila keduanya ada, `max_results` yang berlaku.
Keduanya dibatasi `TEORION_MAX_PER_PAGE` (100, sama dengan `max:100` pada aturan
validasi). Nilai di bawah 1 atau yang bukan angka, dan halaman tanpa keduanya,
memakai default (`TEORION_DEFAULT_PER_PAGE`, 10).

`pagination=cursor` memerlukan sort menurut kolom yang ada di barisnya; tanpa sort
sama sekali, daftarnya diurutkan menurut key model. Yang tidak bisa diikuti cursor
dijawab 400 dengan menyebut parameternya (`Sort column [comments_count] cannot be
used with cursor pagination.`):

- `order_null_bottoms[]`;
- sort dari `customSorts` atau `sortScope` yang memakai ekspresi (`orderByRaw`),
  atau kolom tabel yang di-join tetapi tidak dipilih;
- sort menurut nilai yang dihitung query, misalnya `comments_count`, kecuali di
  SQLite;
- sort menurut kolom yang berisi byte atau list.

Bila urutan seperti itu berasal dari Anda sendiri (`defaultSort`, sebuah scope),
yang ditolak adalah `pagination`. `cursor` yang bukan milik daftar itu memberikan
halaman pertama. Semua baris hanya terbaca bila sort-nya unik, jadi akhiri dengan
key (`?sort=title,id`), dan baris yang berisi `NULL` di kolom sort bisa tidak ikut
([Database](database.md#paginasi)).

Kolom sort atau scope di luar whitelist dijawab 400 dengan pesan dari
laravel-teorion (`Sort column [password] is not in the allowed sorts
list.`), begitu pula filter wajib yang tidak ada. Relasi di luar
`allowedWiths`, yang berisi path lengkap (`author` tidak membuka
`author.posts`), atribut tersembunyi di luar `allowedVisibles` (kosong
secara default: laravel-teorion membiarkan client membuka atribut apa pun,
Daravel tidak), dan scope yang diizinkan tetapi tidak didefinisikan model,
dilewati, kecuali `TEORION_STRICT` (default mengikuti `APP_DEBUG`) juga
menolaknya.

Client hanya bisa mencapai kolom relasi yang Anda daftar, per path relasi:
`withs[]=author:name` memuat satu kolom itu, `withs[]=author` memuat semua
kolom di daftar, begitu pula `withs[]=author.country` untuk `author` yang
dilewatinya. Relasi tanpa daftar, atau dengan daftar kosong, dimuat utuh, dan permintaan kolom untuknya
ditolak, begitu pula kolom lain (dilewati, atau dalam mode strict `Column
[password] of relation [author] is not in the allowed with columns list.`).
Key yang dipakai relasi untuk mencocokkan ditambahkan, sehingga
`author:name` tetap menemukan author-nya. Tulis nama kolom biasa:
`users.name` tidak membuka apa pun, dan relasi yang daftarnya tidak berisi
nama lain tidak dimuat.

```dart
@override
Map<String, List<String>> get allowedWithColumns => {
  'author': ['id', 'name', 'avatar'],
  'author.country': ['name'],
};
```

## Filter
<!-- sha256:ab4dedb21cfa -->

| Filter | SQL |
| :-- | :-- |
| `Filter.exact()` | `col = ?` |
| `Filter.like()`, `Filter.multiLike([...])` | `col LIKE %?%`, `(a LIKE %?% OR b LIKE %?%)` |
| `Filter.boolean()` | `col = 1` atau `0` |
| `Filter.null_()` | `col IS NOT NULL` untuk nilai true, `IS NULL` selain itu |
| `Filter.enum_(col, values)` | `col = ?` untuk salah satu `values`; nilai lain tidak cocok dengan apa pun |
| `Filter.in_()` | `col IN (...)` dari `a,b` atau `col[]=a&col[]=b` |
| `Filter.date()`, `Filter.dateRange(col, 'start_date', 'end_date')` | `DATE(col) = ?`, `col BETWEEN ? AND ?` |
| `Filter.between()`, `Filter.range()` | `BETWEEN` dari `a,b`; `>=`/`<=` dari `<param>_min` / `<param>_max` |
| `Filter.gt(col, orEqual)`, `Filter.lt(...)` | `col > ?`, `col < ?` |
| `Filter.has('comments')` | `EXISTS` / `NOT EXISTS` |
| `Filter.jsonContains()` | `whereJsonContains(col, value)` |
| `Filter.callback((query, value, param, request) {...})` | Milik Anda |
| `Filter.scope('name')` | Scope model, diberi request (`ScopeFilter` di laravel-teorion) |
| `Filter.scopeValue('name')` | Scope model, diberi nilai filter setelah `alias` dan `withDefault` (khusus Daravel) |
| `Filter.macro('name')` | Tipe yang didaftarkan dengan `FilterMacroRegistry.register` |

Masing-masing menerima `.alias('q')`, `.withDefault(value)`, dan
`.required()`. `range` dengan alias `v` membaca `v_min` dan `v_max`, dan
`views_min` atau `views_max` dari nama yang dideklarasikan hanya untuk batas
yang aliasnya tidak dikirim: bila keduanya dikirim, alias yang berlaku, seperti
pada setiap filter. `dateRange` menamai parameternya sendiri, jadi alias tidak
berpengaruh di sana. Default keduanya adalah list berisi dua batas, untuk
request tanpa satu pun batas, dan `null` membiarkan satu batas terbuka:
`Filter.range().withDefault([100, null])`. Dengan `.required()`, salah satu
batas harus ada; nama yang dideklarasikan saja (`?views=1`) tidak cukup.
Nama dengan garis bawah (`enum_`, `in_`, `null_`) menghindari keyword Dart.

Dengan kedua batas, `Filter.dateRange()` membandingkan dengan awal hari
terakhir, seperti `BETWEEN`: kirim batas akhir beserta jamnya agar hari itu
ikut sampai detik terakhirnya (`end_date=2026-12-31 23:59:59`). Kolom dengan
pecahan detik masih punya baris sesudah itu; untuk kolom seperti itu,
deklarasikan rentang setengah terbuka, dengan
`'from': Filter.gt('created_at', true)` dan `'before': Filter.lt('created_at')`,
lalu kirim hari sesudah hari terakhir (`from=2026-12-01&before=2027-01-01`).

### Scope dan sort di model
<!-- sha256:a0dd5e4a857b -->

Agar query listing tetap berada di model, sebagai scope Laravel yang
menerima argumennya, petakan parameter URL ke scope tersebut:
`Filter.scopeValue` memanggil scope dengan nilainya, dan `sortScope`
mengirim setiap sort yang diizinkan ke satu scope dengan `[column,
direction]`. Model pun tidak perlu tahu apa pun tentang request atau nama
parameternya.

```dart
// Di definisi model:
scopes: {
  'search': (q, args) => q.where('title', 'like', '%${args.first}%'),
  'sortBy': (q, args) => switch (args[0]) {
    'popularity' => q.orderBy('views', args[1]! as String),
    final column => q.orderBy(column! as String, args[1]! as String),
  },
},

final class PostQueryFilter extends QueryFilter<Post> {
  @override
  Map<String, Filter> get filters => {
    'search': Filter.scopeValue('search').alias('q'),
  };

  @override
  List<String> get allowedSorts => ['title', 'popularity'];

  @override
  String? get sortScope => 'sortBy';
}
```

Sebuah sort lebih dulu menuju entri `customSorts`-nya, lalu ke `sortScope`,
lalu ke `ORDER BY column`; sort default menempuh jalur yang sama, dan hanya
`allowedSorts` yang sampai ke salah satunya. `Filter.scope` tetap mengikuti
perilaku laravel-teorion dan meneruskan request. Scope yang tidak
didefinisikan model dilewati. Dengan `TEORION_STRICT`, `Filter.scopeValue`
melempar error, sedangkan `Filter.scope` tetap melewatinya. `sortScope` yang tidak
didefinisikan model selalu melempar error, pada sort pertama.

## Validasi, dokumentasi, dan audit
<!-- sha256:bc6e5bd5d7e4 -->

`PostQueryFilter().validationRules` memberi form request aturan untuk
parameter listing dan setiap filter (`HasQueryFilterRules` dari
laravel-teorion); `openApiParameters` mendeskripsikannya untuk referensi
API. Sebuah range tercantum dengan kedua batasnya (`views_min`, `views_max`).

Dengan `TEORION_AUDIT_ENABLED=true`, setiap listing mengirim `QueryAudited`
berisi fingerprint (SHA-256 dari filter, model, dan parameter request, tanpa
memedulikan urutan dan halamannya), mode terminal, jumlah hasil, durasi,
dan user; `TEORION_AUDIT_LOG` juga mencatatnya ke log, dan
`TEORION_AUDIT_SAMPLE_RATE` mengaudit sebagian fingerprint, selalu yang
sama.

## Perbedaan dengan laravel-teorion
<!-- sha256:ca0725dc54a9 -->

- `order_null_bottoms[]` hanya menerima kolom sort yang diizinkan, dengan
  quoting; laravel-teorion menulis nilainya ke SQL apa adanya.
- `withs[]=relation:columns` hanya menerima kolom yang didaftar
  `allowedWithColumns`; laravel-teorion meneruskan kolom apa pun, termasuk
  yang tersembunyi.
- `Filter.range()` dan `Filter.dateRange()` berlaku saat parameternya
  sendiri ada (`views_min`, `start_date`); laravel-teorion juga butuh
  parameter yang dideklarasikan itu sendiri.
- Penolakan berupa 400, bukan 500.

## Padanan Laravel
<!-- sha256:49cb01c92479 -->

Bagian lain dari Laravel yang ikut didukung, beserta API yang bisa dicari di pub.dev.

| Laravel | Daravel | API | Catatan |
| :-- | :-- | :-- | :-- |
| `php artisan make:query-filter PostQueryFilter` | `dartisan make:query-filter Post` | `QueryFilterRegistry` | Didaftarkan di bootstrap/query_filters.dart (tanpa reflection). |
