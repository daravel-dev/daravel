<!-- source: medialibrary.md sha256:09f28163dce5 -->
# Media library

`daravel_medialibrary` melekatkan file ke model, seperti
[spatie/laravel-medialibrary](https://spatie.be/docs/laravel-medialibrary)
v11: satu tabel `media` untuk semua model, collection, dan konversi gambar
(thumbnail dan preview) yang dibuat dari file asli. Baris dan file mengikuti
layout Spatie, sehingga aplikasi Laravel yang memakai database dan disk yang
sama bisa membaca, menyajikan, dan menghapus media yang ditambahkan Daravel,
begitu pula sebaliknya. Gambar dikonversi dengan Dart murni, tanpa GD atau
ImageMagick di container.

```bash
dartisan pub:add media
```

`pub:add` menambahkan dependency, `.withMediaLibrary()`, migration `media`,
dan command `media:*`. Setelah itu:

```bash
dartisan migrate
dartisan storage:link   # menyajikan disk public di /storage
```

## Model

Model yang memiliki media memakai mixin `InteractsWithMedia` dan mendaftarkan
`MediaObserver`, yang menghapus media beserta file-nya bersama model
tersebut. Tambahkan model ke `withModels(...)` agar konversi di queue bisa
memuatnya.

<!-- include: packages/daravel_medialibrary/test/guide_examples_test.dart#media-model -->
```dart
final class Post extends Model with InteractsWithMedia {
  static final ModelDefinition<Post> definition = ModelDefinition<Post>(
    table: 'posts',
    factory: Post.new,
    observers: [MediaObserver<Post>()],
  );

  @override
  ModelDefinition<Post> get modelDefinition => Post.definition;

  static ModelQuery<Post> query() => definition.query();
  static Future<Post> findOrFail(Object id) => query().findOrFail(id);

  @override
  void registerMediaCollections() {
    addMediaCollection('cover').singleFile();
    addMediaCollection('attachments')
        .acceptsMimeTypes(['application/pdf', 'image/jpeg', 'image/png']);
  }

  @override
  void registerMediaConversions([Media? media]) {
    addMediaConversion('thumb').fit(Fit.crop, 300, 200).nonQueued();
    addMediaConversion('preview').width(1200).performOnCollections(['cover']);
  }
}
```
<!-- /include -->

`query()` dan `findOrFail` adalah dua dari static yang ditulis `make:model`.

Model yang memakai soft delete menyimpan media-nya sampai di-force delete.
`post.deletePreservingMedia()` menghapus model dan mempertahankan media-nya.

## Menambahkan file

<!-- include: packages/daravel_medialibrary/test/guide_examples_test.dart#media-add -->
```dart
// routes/api.dart
void apiRoutes(Router router) {
  router.post('/posts/{post}/cover', (request) async {
    final post = await Post.findOrFail(request.param<int>('post'));
    final data = await request.validate({'cover': Rules.required().image()});
    final media = await post
        .addMedia(data.file('cover'))
        .usingName('Cover')
        .withCustomProperties({'alt': 'The harbour at dawn'})
        .toMediaCollection('cover');
    return {'url': media.url(), 'thumb': media.url('thumb')};
  });
}
```
<!-- /include -->

Seperti route model binding dan `$request->validate()` di Laravel, post
yang tidak ada menjadi 404, dan `cover` yang tidak dikirim atau bukan
gambar menjadi 422.

`addMediaFromBytes(bytes, fileName: ...)`, `addMediaFromPath(path)`, dan
`addMediaFromDisk(path, disk: ...)` menambahkan file dari sumber lain.
`toMediaCollection(collection, disk)` menyimpan file di disk collection
(`useDisk('s3')`), atau di `MEDIA_DISK` bila collection tidak memilih disk.

File ditolak dengan `FileCannotBeAdded` bila ukurannya melebihi
`MEDIA_MAX_FILE_SIZE` (10 MiB), bila collection-nya tidak menerimanya,
bila salah satu bagian namanya adalah ekstensi yang bisa dijalankan web
server (`php`, `phtml`, `phar`, `cgi`, `jsp`, ...; termasuk `shell.php.jpg`),
atau bila nama dan isinya tidak sepakat dan salah satunya berupa halaman
atau dokumen XML (lihat di bawah).
Nama file dibersihkan seperti Spatie: karakter kontrol dibuang, spasi serta
`#`, `/`, `\` diganti `-`.

### Nama dan tipe konten

Tipe di `mime_type` dibaca dari isinya, tetapi di tempat file disajikan,
namanya yang menentukan `Content-Type`-nya:

- **Disk lokal** tidak punya tipe sendiri: web server di `public/storage`
  (`dartisan storage:link`, seperti di Laravel) dan `Storage.response`
  mengirim tipe dari nama file-nya.
- **S3** menyimpan setiap objek dengan tipe dari ekstensinya (lihat
  [Penyimpanan S3](s3.md#memakai-disk)).

Karena itu halaman atau dokumen XML (termasuk SVG) hanya ditambahkan
dengan nama bertipe sama, dan nama bertipe seperti itu hanya untuk isi
seperti itu, apa pun yang diterima collection. Gambar bernama `y.html` (PNG
bagi pemeriksaan isi, halaman bagi browser yang diberi tahu `text/html`),
halaman bernama `y.jpg`, dan potongan HTML bernama `y.html` (teks bagi
pemeriksaan isi: hanya `<!DOCTYPE html` atau `<html` yang dianggap
halaman, dan SVG harus diawali `<svg` atau `<?xml`) ditolak dengan
`FileCannotBeAdded`. Semua tipe XML dihitung satu: XML bernama `ride.gpx`
ditambahkan sebagai `text/xml`.

Setiap ekstensi pada nama dihitung, bukan hanya yang terakhir, karena
Apache memberi tipe sebuah file dari setiap ekstensinya: `y.html.fr`,
`y.html.foo`, dan `y.html.` ditolak untuk gambar seperti `y.html`, begitu
pula `photo.svg.png`. Ekstensi yang dimaksud adalah yang dikenal Daravel
(`mimeTypeOf`) dan ekstensi halaman, XML, dan script dari `mime.types`
Debian (`.xhtm`, `.xsd`, ...). Isi yang diawali sesuatu yang dianggap
markup oleh sniffer browser (`<p`, `<script`, `<!--`, `<svg`, ... setelah
spasi), meski pemeriksaan isi membacanya sebagai biner (markup diikuti
NUL), membutuhkan nama bertipe yang dikenal: server bisa tidak mengirim
tipe untuk `README` atau `y.foo`, dan browser menebaknya sebagai halaman.

Tipe yang dikenal Daravel belum tentu dikenal web server: `y.log` dan
`y.conf` adalah `text/plain` bagi `mimeTypeOf`, dan tidak ada di
`mime.types` Debian, sehingga Apache mengirimnya tanpa tipe dan browser
menebak isinya. Beri server `public/storage` tipe default dan
`X-Content-Type-Options: nosniff`: di nginx, `default_type
application/octet-stream;` dan `add_header X-Content-Type-Options nosniff;`
di `location`-nya (`add_header` di sana menggantikan setiap `add_header`
yang akan diwarisi `location` itu dari blok `server`, jadi ulangi yang
Anda perlukan); di Apache, `Header set X-Content-Type-Options nosniff`,
dan `ForceType application/octet-stream` di dalam `<FilesMatch>` untuk
nama tanpa ekstensi yang dikenal (`DefaultType` tidak berbuat apa pun
sejak Apache 2.3). `Storage.response` sudah mengirim `nosniff`.

Nama script (`.js`, `.mjs`) menerima teks, karena JavaScript adalah teks
bagi pemeriksaan isi dan browser tidak menjalankan script yang dikirim
kepadanya, hanya script yang disertakan sebuah halaman; gambar, PDF,
arsip, halaman, atau XML dengan nama seperti itu ditolak. Meski begitu,
teks bernama `.js` diterima, dan script yang disimpan di origin aplikasi
sendiri memenuhi `script-src 'self'`: bersama injeksi HTML di tempat lain,
ia mengalahkan Content Security Policy tersebut. Di tempat pengguna
meng-upload, daftarkan tipe yang diterima collection (`acceptsMimeTypes`).
Spatie menyerahkan semua ini pada validasi aplikasi, di mana rule `mimes`
Laravel memeriksa isi dan rule `extensions`-nya memeriksa nama.

`MEDIA_CHECK_NAME_MATCHES_CONTENT=false` mematikan pemeriksaan ini, untuk
aplikasi yang penggunanya tidak pernah memilih nama sekaligus isi sebuah
file. Dengan begitu gambar bernama `y.html` ditambahkan, dan disk publik
lokal maupun S3 menyajikannya sebagai halaman yang menjalankan script di
origin aplikasi.

Collection yang menerima `image/svg+xml` atau `text/html` tetap membuat
file seperti itu disajikan inline, dan SVG atau halaman dari disk publik
bisa menjalankan script di origin aplikasi: sajikan dari domain lain, atau
sebagai lampiran (`Storage.download`, temporary URL dengan
`responseContentDisposition`).

## Membaca dan menghapus

<!-- include: packages/daravel_medialibrary/test/guide_examples_test.dart#media-read -->
```dart
final cover = await post.getFirstMediaUrl('cover', 'thumb');
for (final file in await post.getMedia('attachments')) {
  Log.info('${file.fileName} (${file.humanReadableSize}) ${file.url()}');
}
await post.clearMediaCollection('attachments');
await post.deleteMedia(mediaId);
```
<!-- /include -->

`Media` memiliki `name`, `fileName`, `mimeType`, `size`, `disk`,
`customProperties` (`getCustomProperty('alt')`), `url([conversion])`,
`path([conversion])` relatif terhadap disk, dan `bytes([conversion])`.
`media.toJson()` menambahkan `original_url` dan `preview_url` seperti Spatie.
`getFirstMediaUrl` mengembalikan `useFallbackUrl(...)` collection, atau `''`,
saat collection kosong.

## Konversi

Konversi adalah JPEG yang dibuat dari sebuah gambar, bernama
`<nama file>-<konversi>.jpg` di direktori `conversions` media tersebut,
sesuai penamaan Spatie. Manipulasi dijalankan sesuai urutan pemanggilannya,
masing-masing pada hasil manipulasi sebelumnya, seperti di Spatie:

| Method | Hasil |
| :-- | :-- |
| `width(w)`, `height(h)` | Lebar atau tinggi tersebut, sisi lain mengikuti rasio aspek; jadi `width(200).height(200)` me-resize dua kali |
| `fit(Fit.contain, w, h)` | Di dalam kotak; `Fit.max` tanpa memperbesar; `Fit.fill` dan `Fit.fillMax` lalu mengisi kotak dengan putih |
| `fit(Fit.crop, w, h)` | Tepat seukuran kotak, dipotong dari tengah |
| `fit(Fit.stretch, w, h)` | Tepat seukuran kotak, rasio aspek diabaikan |
| `crop(w, h, CropPosition.top)` | Potongan di posisi tertentu |
| `quality(85)` | Kualitas JPEG (default 75, seperti GD) |
| `format(ImageFormat.png)`, `keepOriginalImageFormat()` | PNG, GIF, BMP, atau TIFF sebagai ganti JPEG |
| `greyscale()`, `blur(10)` | Filter |

File JPEG, PNG, GIF, WebP, BMP, dan TIFF bisa dikonversi, setelah rotasi
EXIF-nya diterapkan. WebP dan AVIF tidak bisa ditulis: `package:image` tidak
memiliki encoder untuk keduanya.

Konversi berjalan di queue (`PerformConversionsJob`, di `MEDIA_QUEUE`),
kecuali konversi menyatakan `nonQueued()` atau
`QUEUE_CONVERSIONS_BY_DEFAULT=false`; di queue `sync` konversi langsung
berjalan. Pemrosesan gambar sendiri berjalan di worker dari pool
`Concurrency` milik framework, sehingga foto besar tidak menahan request
lain.

### Batas

File berukuran satu megabyte bisa menyatakan 16 000 x 16 000 piksel:
men-decode-nya memakan waktu 2 detik dan memori 2 GiB. Karena itu ukuran
gambar dibaca lebih dulu dari header-nya, dan gambar yang menyatakan lebih
dari `MEDIA_MAX_IMAGE_PIXELS` piksel (40 juta) atau lebih dari
`MEDIA_MAX_IMAGE_FRAMES` frame (1 000) tidak di-decode. Konversinya gagal
dengan `ImageTooLargeException` (sebuah `ImageConversionException`) seperti
konversi lain yang gagal: file aslinya tetap tersimpan, konversi
`nonQueued()` membuat `toMediaCollection` melempar exception, dan konversi
di queue menggagalkan job-nya.

Piksel dihitung sebagai RGBA 8-bit, 4 byte per piksel, sehingga buffer
gambar hasil decode ikut dibatasi: lebar x tinggi, dikali jumlah frame
untuk animasi, halaman-halaman TIFF dijumlahkan, dan piksel yang di-decode
menjadi lebih dari 4 byte dihitung sebanyak jumlah byte-nya dibagi 4. PNG
RGBA 16-bit dihitung dua kali (1,5 kali tanpa alpha), TIFF RGBA 32-bit
atau float 32-bit empat kali, dan TIFF float 64-bit delapan kali per
channel (32 kali untuk RGBA), karena `package:image` mengalokasikan empat
double untuk setiap sampelnya. Piksel dengan byte lebih sedikit, abu-abu
atau dengan palet, tetap dihitung satu, dan palet TIFF menambahkan jumlah
byte-nya dibagi 4 (65 536 warna masing-masing 6 byte untuk halaman
16-bit). Buffer tempat TIFF di-decode, satu strip atau tile setiap kali,
juga dibatasi oleh batas yang sama, dihitung dari sampelnya.

Metadata punya batasnya sendiri, yang diperiksa sebelum `package:image`
membaca file: `package:image` menyimpan profil ICC, EXIF, dan teks gambar
bersama setiap frame animasi, dan membaca ulang nilai tag TIFF untuk
setiap direktori yang menunjuk ke nilai itu. TIFF 226 KB dengan 1 000
direktori yang berbagi nilai memakan 1,5 GiB, WebP animasi 1 MB dengan
profil ICC 1 MiB memakan 2,0 GiB. Karena itu gambar tidak dikonversi bila:

- profil ICC, EXIF, dan teksnya (`tEXt` PNG), dihitung sekali untuk setiap
  frame, berjumlah lebih dari 16 MiB;
- direktori TIFF dan nilai tag-nya berjumlah lebih dari 16 MiB, dengan
  setiap nilai rasional dihitung 64 byte (objek hasil bacaannya), begitu
  pula EXIF WebP;
- direktori TIFF, atau EXIF di JPEG atau WebP, beserta nilainya berjumlah
  lebih dari byte yang memuatnya, dengan kelonggaran 64 KiB: direktori
  itu berbagi nilai;
- direktorinya memuat lebih dari 65 536 entri, entri EXIF WebP dihitung
  sekali untuk setiap frame;
- TIFF punya halaman lebih banyak dari `MEDIA_MAX_IMAGE_FRAMES`, dihitung
  sebelum halaman mana pun dibaca.

EXIF kamera berisi beberapa ratus entri dalam segmen JPEG yang paling
besar 64 KB, dan profil ICC berukuran beberapa KB sampai beberapa MB; TIFF
faks 1 000 halaman berisi sekitar 20 000 entri. GIF tidak menyimpan
metadata bersama frame-nya, dan BMP tidak punya metadata.

Nilai default ini menerima foto dari kamera 24 atau 33 MP; naikkan nilainya
untuk foto yang lebih besar (kamera 45 MP, mode 48 MP pada ponsel), dan
memori ikut bertambah. Mengonversi satu gambar pada batas default, ke lebar
100 atau dalam ukuran penuh, memakan paling banyak 470 MiB pada puncaknya
dalam pengukuran kami (`package:image` 4.13.1), untuk TIFF 32-bit dengan
kompresi deflate. JPEG progresif empat komponen 40 MP memakan 448 MiB, TIFF
dengan kompresi JPEG 372 MiB, JPEG baseline 40 MP 130 MiB, dan file PNG,
WebP, serta TIFF tanpa kompresi pada batasnya, termasuk yang 16-bit dan
floating-point, 87 sampai 317 MiB. Metadata pada batasnya, dalam file
sebesar 10 MiB yang diizinkan `MEDIA_MAX_FILE_SIZE`, memakan paling banyak
112 MiB (WebP 1 000 frame dengan profil ICC 16 KB), dan TIFF pada batas
piksel dan batas metadata sekaligus 592 MiB. Isi selain JPEG, PNG, GIF,
WebP, BMP, dan TIFF tidak dikonversi, apa pun nama file-nya.

Setiap gambar yang dibuat konversi juga dibatasi oleh
`MEDIA_MAX_IMAGE_PIXELS`, dihitung dengan cara yang sama, sebelum gambar
itu dibuat: setiap frame gambar hasil resize, kanvas `Fit.fill`,
`Fit.fillMax`, dan `Fit.crop` (satu frame RGBA 8-bit), serta channel
hasil konversi gambar berpalet oleh `greyscale()` dan `blur()`.
`width()` dan `height()` mengikuti rasio aspek file yang diunggah,
sehingga PNG 159 byte berukuran 1 x 40 000 piksel yang dikonversi ke
lebar 100 akan menjadi 100 x 4 000 000 piksel: dulu memakan 50,6 detik
dan 432 MiB, kini ditolak dalam 4 ms. Selebihnya aturan resize Spatie
tetap sama; `fit(Fit.max, 100, 100)` mengonversi file itu menjadi
1 x 100. Ukuran di bawah 1 pada `width()`, `height()`, `fit()`, atau
`crop()` menggagalkan konversi dengan `ImageConversionException`.

Konversi menyimpan metadata yang ditulis `package:image`: konversi JPEG
menyimpan EXIF file asli, termasuk posisi GPS-nya, dan profil ICC-nya,
konversi TIFF menyimpan EXIF-nya, konversi PNG menyimpan profil ICC-nya;
GIF dan BMP tidak menyimpan apa pun. Thumbnail dari TIFF 10 MB berisi
nilai tag menjadi JPEG 9,9 MB.

Satu isolate menjalankan paling banyak `MEDIA_MAX_CONCURRENT_CONVERSIONS`
konversi sekaligus (2); sisanya menunggu giliran. Memori satu konversi bisa
terpakai sebanyak itu kali lipat: dua file TIFF tadi pada kedua batas
sekaligus memakan 1 155 MiB pada puncaknya. Dengan `serve --isolates=N`
setiap isolate menghitungnya sendiri, sehingga N isolate bisa menjalankan
2 x N konversi sekaligus. `activeImageConversions` memberi tahu berapa yang
sedang berjalan.

## Command

| Command | Fungsinya |
| :-- | :-- |
| `media:regenerate [modelType] [--ids=1,2] [--only=thumb] [--only-missing]` | Membuat ulang konversi setelah definisinya berubah |
| `media:clean [--disk] [--dry-run] [--force]` | Menghapus konversi yang tidak lagi didefinisikan model dan direktori media tanpa baris |

## Pengaturan

| Variabel | Default | |
| :-- | :-- | :-- |
| `MEDIA_DISK` | `public` | Disk untuk collection yang tidak memilih disk |
| `MEDIA_MAX_FILE_SIZE` | `10485760` | Ukuran file terbesar, dalam byte |
| `MEDIA_MAX_IMAGE_PIXELS` | `40000000` | Jumlah piksel terbanyak yang boleh dinyatakan gambar untuk konversinya, dihitung sebagai RGBA 8-bit |
| `MEDIA_MAX_IMAGE_FRAMES` | `1000` | Jumlah frame terbanyak yang boleh dimiliki gambar untuk konversinya |
| `MEDIA_MAX_CONCURRENT_CONVERSIONS` | `2` | Konversi yang dijalankan satu isolate sekaligus |
| `MEDIA_QUEUE` | queue default | Queue untuk job konversi |
| `QUEUE_CONVERSIONS_BY_DEFAULT` | `true` | Konversi tanpa `nonQueued()` dijalankan di queue |
| `MEDIA_PREFIX` | tidak ada | Direktori di depan setiap direktori media |
| `MEDIA_VERSION_URLS` | `false` | Menambahkan `?v=<updated_at>` ke URL |
| `MEDIA_CHECK_NAME_MATCHES_CONTENT` | `true` | Menolak file yang nama dan isinya tidak sepakat bila salah satunya halaman atau XML ([Nama dan tipe konten](#nama-dan-tipe-konten)) |

## Media Laravel

`bench/interop/medialibrary.sh` menjalankan Laravel 12 dengan
spatie/laravel-medialibrary 11.23 dan Daravel di satu database SQLite dan
satu disk public. Migration Spatie membuat tabelnya; masing-masing membaca
baris, custom property, dan konversi (ukuran sama) dari sisi lain,
menyajikannya di URL yang sama, dan menghapusnya beserta file-nya.
`model_type` sebuah model adalah morph class-nya (`App\Models\Post` secara
default, atau alias `Relation.morphMap()`), sama seperti yang disimpan
Laravel.

## Padanan Laravel

Bagian lain dari Laravel yang ikut didukung, beserta API yang bisa dicari di pub.dev.

| Laravel | Daravel | API | Catatan |
| :-- | :-- | :-- | :-- |
| `php artisan media-library:regenerate` | `dartisan media:regenerate` | `MediaRegenerateCommand` |  |
| `php artisan media-library:clean` | `dartisan media:clean` | `MediaCleanCommand` |  |
