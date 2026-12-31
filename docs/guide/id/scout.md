<!-- source: scout.md -->
<!-- sha256:f1d3da6de2e9 -->
# Pencarian (daravel_scout)

`daravel_scout` adalah engine `database` dari Laravel Scout: pencarian berjalan di
tabel model itu sendiri, tanpa indeks yang harus disinkronkan. Di PostgreSQL dengan
pgvector, atau di MariaDB 11.7 atau lebih baru, paket ini juga bisa mencari
berdasarkan makna.

```bash
dart pub add daravel_scout
```

## Mencari
<!-- sha256:996e8a9ebcf1 -->

Tambahkan `Searchable` ke model dan sebutkan kolom yang dicari. Model baru belum
punya attribute, jadi `toSearchableArray` harus mencantumkannya, seperti di Scout.

```dart
import 'package:daravel_scout/daravel_scout.dart';

final class Post extends Model with Searchable {
  // ... definition dan accessor

  @override
  Map<String, Object?> toSearchableArray() => {'title': null, 'body': null};

  @override
  List<String> get searchUsingFullText => const ['body'];

  @override
  List<String> get searchUsingPrefix => const ['title'];
}

final posts = await Scout.search(
  Post.definition,
  'laravel',
).where('published', true).take(10).get();
```

Setiap kolom dicocokkan dengan `LIKE` (`ILIKE` di PostgreSQL), dan `query%` untuk
kolom prefix. Query berupa angka juga dicocokkan dengan key bila
`toSearchableArray` memuat key itu (`{'id': null, 'title': null, 'body': null}`) dan
key-nya bilangan bulat yang dihitung database. Hasil diurutkan dari yang terbaru;
dengan kolom full text di PostgreSQL, berdasarkan relevansi; dengan kolom full text di
MySQL atau MariaDB, sesuai urutan database menemukannya, jadi tentukan sendiri dengan
`orderBy` bila urutan itu penting. Semua ini sama seperti di Scout, begitu juga
`whereIn`, `whereNotIn`, `orderBy`, `first`, `keys`, `paginate`, dan `constrain` untuk
menambah query database.

`searchUsingFullText` adalah `#[SearchUsingFullText]` di Scout: `tsvector` di
PostgreSQL dan `MATCH` di MySQL atau MariaDB, yang membutuhkan index `FULLTEXT` atas
tepat kolom-kolom itu. `fullTextOptions` mengatur `mode` (`phrase` atau `websearch` di
PostgreSQL, `boolean` di MySQL dan MariaDB) dan, di PostgreSQL, `language` (`english`), baik untuk pencocokan maupun untuk urutannya. SQLite tidak punya full text search, jadi kolom full text melempar error
di sana.

Tidak ada `scout:import` dan `scout:flush`: baris dicari langsung di tabelnya, jadi
tidak ada indeks yang harus diisi atau dikosongkan, dan dengan engine `database` di
Scout pun `scout:flush` tidak melakukan apa-apa. Model yang di-soft delete tidak
ikut; `constrain((q) => q.withTrashed())` menemukannya juga, seperti `withTrashed` di
Scout.

Di PostgreSQL, sebuah baris tidak cocok bila salah satu dari beberapa kolom full
text-nya `NULL`, meskipun kolom lain memuat kata yang dicari, sama seperti di
Laravel: index atas gabungan kolom hanya terpakai untuk bentuk kondisi ini. Jadikan
kolomnya `NOT NULL DEFAULT ''`, atau cari di satu kolom saja.

## Mencari berdasarkan makna
<!-- sha256:9c94e883da5e -->

Tentukan kolom vector dan apa yang di-embed, lalu berikan Scout fungsi yang mengubah
teks menjadi vector. Scout memakai `laravel/ai` untuk itu; di sini Anda yang
memasangnya, di `createApp()`, supaya setiap worker isolate dan command memilikinya.

```dart
@override
String? get searchableEmbeddingColumn => 'embedding';

@override
Object? toSearchableEmbedding() => body; // atau List<num> yang sudah ada

// Future<List<List<double>>> embed(List<String> texts)
Scout.embedder = myEmbeddingService.embed;
await Scout.makeSearchable(posts); // menulis vector-nya

final similar = await Scout.search(
  Post.definition,
  'deploying apps',
).semantic(0.7).get();

final both = await Scout.search(
  Post.definition,
  'deploying apps',
).hybrid(textWeight: 1, semanticWeight: 2).get();
```

Yang dilakukan `scout:import` untuk engine ini di Laravel adalah menulis vector
baris yang sudah ada; di sini itu satu baris, di command Anda sendiri atau di
migration: `await Post.definition.query().chunkById(500, Scout.makeSearchable);`.

`semantic` menyisakan baris yang setidaknya semirip itu (default 0,6), yang terdekat
lebih dulu. `hybrid` menggabungkan peringkat teks dan makna dengan reciprocal rank
fusion, seperti Scout; yang diperingkat adalah 1 000 pertama dari masing-masing, dan
`get()` mengembalikan paling banyak 1 000 model, juga dengan `take` yang lebih besar.
Keduanya tidak bisa digabung dengan `orderBy`. Kolomnya
berasal dari `table.vector` ([Database](database.md#kolom-vector)); di SQLite
dan MySQL keduanya melempar error.

`hybrid(rerank: true)` lalu mengurutkan 1 000 model hasil fusion pertama berdasarkan
cosine similarity terhadap vector query, dihitung di Dart (`Float32x4`) pada vector
yang dikembalikan database bersama modelnya, jadi kolom embedding harus tetap
ter-select. Biayanya yang terukur ada di
[README paket](https://github.com/daravel-dev/daravel/blob/main/packages/daravel_scout/README.id.md#rerank).

## Padanan Laravel
<!-- sha256:a157570b02e8 -->

Bagian lain dari Laravel yang ikut didukung, beserta API yang bisa dicari di pub.dev.

| Laravel | Daravel | API | Catatan |
| :-- | :-- | :-- | :-- |
| `use Searchable; public function toSearchableArray()` | `with Searchable; toSearchableArray()` | `Searchable.toSearchableArray` | Hanya engine database. |
| `#[SearchUsingFullText(['body'])]` | `List<String> get searchUsingFullText => ['body']` | `Searchable.searchUsingFullText` |  |
