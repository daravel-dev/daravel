<!-- source: medialibrary.md -->
<!-- sha256:9654fcaebd2d -->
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

`migrate:rollback` dan `migrate:reset` menghapus tabel `media` hanya bila
kosong: tabel yang berisi baris mungkin milik Laravel. Tabel itu dibiarkan, dan
keluarannya menyebut perintah untuk menghapusnya. Setelah `migrate:reset` lalu
`migrate`, nomor model Anda mulai lagi dari 1, dan post baru mendapat media milik
post lama yang bernomor sama. Untuk mulai dari awal pakailah `migrate:fresh`,
yang menghapus semua tabel.

## Model
<!-- sha256:f8e6e97aa70e -->

Model yang memiliki media memakai mixin `InteractsWithMedia` dan mendaftarkan
`MediaObserver`, yang menghapus media beserta file-nya bersama model
tersebut. Media dihapus sebelum barisnya, jadi observer yang `deleting`-nya
bisa membatalkan penghapusan ditulis sebelum `MediaObserver`. Tambahkan model
ke `withModels(...)` agar konversi di queue bisa
memuatnya. Relasi `media` (`InteractsWithMedia.mediaRelation`, `media()`
milik Spatie) memungkinkan sebuah query memuat media semua model-nya
sekaligus (lihat [Membaca dan menghapus](#membaca-dan-menghapus)).

<!-- include: packages/daravel_medialibrary/test/guide_examples_test.dart#media-model -->
```dart
final class Post extends Model with InteractsWithMedia {
  static final ModelDefinition<Post> definition = ModelDefinition<Post>(
    table: 'posts',
    factory: Post.new,
    observers: [MediaObserver<Post>()],
    relations: {'media': InteractsWithMedia.mediaRelation},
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

`registerMediaConversions` menerima media yang dikonversi. Saat file
ditambahkan, method ini juga dipanggil dengan media yang belum disimpan,
untuk memeriksa antrean konversi sebelum apa pun disimpan. Media itu belum
punya `id`, dan membacanya melempar error: periksa `media.exists` lebih dulu.

Model yang memakai soft delete menyimpan media-nya sampai di-force delete.
`post.deletePreservingMedia()` menghapus model dan mempertahankan media-nya.

## Menambahkan file
<!-- sha256:982af81a8295 -->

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

`addMediaFromBytes(bytes, fileName: ...)`, `addMediaFromPath(path)`,
`addMediaFromDisk(path, disk: ...)`, `addMediaFromStream(stream,
fileName: ...)`, `addMediaFromBase64(data)`, dan `addMediaFromUrl(url)`
menambahkan file dari sumber lain. `toMediaCollection(collection, disk)` menyimpan file di disk
collection (`useDisk('s3')`), atau di `MEDIA_DISK` bila collection tidak
memilih disk. Setiap instance aplikasi yang berjalan sebagai cluster harus
melihat disk itu: dengan `APP_CLUSTERED=true`, atau di production bila
tidak diset, server memperingatkan bila `MEDIA_DISK` menyimpan file-nya di
satu mesin ([Beberapa replika](deployment.md#beberapa-replika)).

Upload, path lokal, stream, dan file dari disk lain di-stream ke disk,
tidak pernah ditampung utuh di memori: hanya 64 KiB pertamanya yang
disimpan untuk membaca tipe dari isinya. File yang diambil
`addMediaFromDisk` dari disk yang sama dengan tujuan media disalin di disk
itu (`Disk.copy`), tidak dibaca lewat aplikasi. Semua sumber itu tetap di
tempatnya: media library menyalin, tidak memindahkan. Konversi tetap
membaca kembali gambar yang tersimpan untuk mengonversinya.

`addMediaFromPath`, `addMediaFromDisk`, dan `addMediaFromStream` membaca
sumbernya, beserta tipenya, saat `toMediaCollection` berjalan, bukan
sebelumnya. `addMediaFromStream` membaca stream-nya sekali, dan menamai
file-nya `text.txt`, seperti Spatie, kecuali diberi `fileName` (stream
halaman, SVG, atau XML membutuhkannya: [pemeriksaan
nama](#nama-dan-tipe-konten) menolaknya sebagai `text.txt`). Ukurannya
baru diketahui setelah dibaca, jadi pembacaan berhenti begitu lebih dari
`MEDIA_MAX_FILE_SIZE` byte masuk, lalu apa yang sudah ditulis dan barisnya
dihapus; pemeriksaan `acceptsFile` collection berjalan setelah stream
ditulis, dan penolakan juga menghapus keduanya. `addMediaFromBase64(data,
allowedMimeTypes: ..., fileName: ...)` menerima base64 dengan atau tanpa
data URI (`data:image/png;base64,...`), menolak data yang bukan base64
kanonik seperti Spatie (`Invalid base64 data provided`) dan, bila
`allowedMimeTypes` diberikan, tipe yang dibaca dari isinya yang tidak ada
di daftar itu (`MimeTypeNotAllowed`; `image/*` mengizinkan semua tipe
gambar, seperti rule `mimetypes` Laravel). File-nya bernama `file` dengan ekstensi tipe tersebut
kecuali diberi `fileName` (di Spatie, nama file sementaranya).

File ditolak dengan `FileCannotBeAdded` bila ukurannya melebihi
`MEDIA_MAX_FILE_SIZE` (10 MiB; sebelum apa pun ditulis bila ukurannya
sudah diketahui), bila collection-nya tidak menerimanya, atau
bila salah satu bagian namanya adalah ekstensi yang bisa dijalankan web
server (`php`, `phtml`, `phar`, `cgi`, `jsp`, ...; termasuk `shell.php.jpg`),
bila nama dan isinya tidak sepakat dan salah satunya berupa halaman atau
dokumen XML (lihat di bawah), atau bila namanya kosong, `.`,
atau `..` setelah dibersihkan.
Nama file dibersihkan seperti Spatie: karakter kontrol dibuang, spasi serta
`#`, `/`, `\` diganti `-`.

### Nama dan tipe konten
<!-- sha256:b98e2f61925a -->

Tipe di `mime_type` dibaca dari isinya. Di tempat file disajikan,
`Content-Type`-nya berasal dari salah satu dari keduanya:

- **S3** menyimpan file asli, dan setiap konversi, dengan tipe yang dibaca
  dari isinya, seperti Spatie mengisi `ContentType` (lihat
  [Penyimpanan S3](s3.md#memakai-disk)). File yang ditambahkan dari bucket
  yang sama disalin dengan tipe itu, bukan tipe sumbernya.
- **Disk lokal** tidak punya tipe sendiri: web server di `public/storage`
  (`dartisan storage:link`, seperti di Laravel) dan `Storage.response`
  mengirim tipe dari nama file-nya.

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
lokal menyajikannya sebagai halaman yang menjalankan script di origin
aplikasi; S3 tetap menyimpan tipe dari isinya.

Collection yang menerima `image/svg+xml` atau `text/html` tetap membuat
file seperti itu disajikan inline, dan SVG atau halaman dari disk publik
bisa menjalankan script di origin aplikasi: sajikan dari domain lain, atau
sebagai lampiran (`Storage.download`, temporary URL dengan
`responseContentDisposition`).

### Dari URL
<!-- sha256:e4b88689b64b -->

```dart
final media = await (await post.addMediaFromUrl(
  'https://cdn.example.com/photos/holiday.jpg',
  allowedMimeTypes: ['image/jpeg', 'image/png'],
)).toMediaCollection('photos');
```

`addMediaFromUrl(url, allowedMimeTypes: ..., fileName: ...)` mengunduh
file, seperti `addMediaFromUrl()` Spatie, dan menjaga request-nya agar URL
yang diberikan pengguna tidak bisa menjangkau jaringan aplikasi itu
sendiri (SSRF):

- Hanya `https://`, kecuali `MEDIA_DOWNLOADER_ALLOW_HTTP=true` juga
  mengizinkan `http://`. Skema lain ditolak dengan `InvalidUrl` dan pesan
  Spatie; begitu pula URL dengan nama pengguna atau password, URL tanpa
  host, host numerik yang tidak ditulis sebagai alamat IP (`2130706433`,
  `0x7f.1`, `127.1`), alamat IPv6 dengan zone id (`[fe80::1%25eth0]`), dan
  port di luar 1 sampai 65535. Port lain apa pun
  diizinkan, seperti di Spatie. Spasi di sekitar URL diabaikan.
- Host di-resolve sebelum koneksi dibuka, dan ditolak bila salah satu
  alamatnya bukan alamat publik: loopback, rentang privat, link-local
  (termasuk `169.254.169.254`, layanan metadata cloud), carrier-grade NAT
  `100.64.0.0/10`, rentang IETF, dokumentasi, benchmarking, dan relay
  6to4, multicast, `240.0.0.0/4` dan broadcast; untuk IPv6, semua alamat
  di luar global unicast `2000::/3` (termasuk `::`, `::1`, `fc00::/7`,
  `fe80::/10`, `ff00::/8`) atau di rentang IETF dan dokumentasinya, serta
  alamat IPv6 yang membungkus alamat IPv4 seperti itu (`::ffff:10.0.0.1`,
  `::ffff:0:10.0.0.1`, NAT64 `64:ff9b::/96`, 6to4).
- Koneksi dibuka ke alamat yang sudah diperiksa, tanpa me-resolve nama itu
  lagi, sehingga DNS tidak bisa menjawab dengan alamat lain di antaranya.
  Lewat TLS, sertifikat diperiksa untuk nama host, yang juga dikirim
  sebagai SNI dan di header `Host`. Koneksi yang gagal, ditolak, atau
  kehabisan waktu ditutup, termasuk saat handshake TLS.
- Redirect diikuti, paling banyak 5 seperti Guzzle (dan karena itu
  `HttpFacadeDownloader` Spatie), masing-masing diperiksa seperti URL
  pertama; dari `https://` ke `http://` hanya bila `http://` diizinkan.
- Tidak ada proxy dari environment yang dipakai dan tidak ada kompresi
  yang diminta; response dengan `Content-Encoding` selain `identity`
  ditolak, jadi tidak ada yang didekompresi.

Host yang tidak ditemukan atau bukan publik, redirect yang ditolak, status
selain 2xx, `206` yang hanya memuat sebagian berkas, response terkompresi, koneksi atau handshake TLS yang gagal,
dan unduhan yang lebih lama dari `MEDIA_DOWNLOADER_TIMEOUT` (30 detik,
dari pemanggilan sampai akhir body; tiap koneksi beserta handshake TLS-nya
mendapat `MEDIA_DOWNLOADER_CONNECT_TIMEOUT`, 10 detik) melempar
`UnreachableUrl`,
sebuah `FileCannotBeAdded`. Pesannya adalah pesan Spatie (``Url `...`
cannot be reached``) dengan URL seperti yang diberikan tetapi tanpa query,
fragment, nama pengguna, atau password-nya, yang bisa berisi rahasia;
`reason`-nya menyebutkan alasannya (`the host has an address that is not
public`, `the server answered with status 404`, ...) untuk log. Keduanya
tidak menyebut alamat hasil resolve host, dan media library tidak
me-log apa pun darinya.

`addMediaFromUrl` kembali begitu jawaban masuk dan 64 KiB pertamanya
terbaca. Tipe dibaca dari bagian itu, tidak pernah dari `Content-Type`, dan
diperiksa terhadap `allowedMimeTypes` (`MimeTypeNotAllowed`). `image/*`
juga menerima `image/svg+xml`, dan SVG yang disajikan inline dari disk
publik bisa menjalankan script di origin aplikasi: sebutkan tipe gambar
yang diinginkan, atau sajikan file seperti itu sebagai attachment.
`Content-Length` yang melebihi `MEDIA_MAX_FILE_SIZE` ditolak sebelum body
dibaca; sisanya di-stream ke disk oleh `toMediaCollection`, yang berhenti
membaca, lalu menghapus apa yang sudah ditulis dan barisnya, begitu lebih
dari `MEDIA_MAX_FILE_SIZE` byte masuk. Panggil `toMediaCollection` segera:
batas waktunya berjalan sejak `addMediaFromUrl`, dan koneksinya ditutup
saat `toMediaCollection` selesai. Response tanpa `Content-Length` maupun
chunked encoding berakhir saat koneksinya berakhir, sehingga tidak bisa
dibedakan dari response yang terpotong: file seperti itu disimpan sejauh
yang sampai.

File diberi nama seperti Spatie menamainya, kecuali diberi `fileName`:
segmen terakhir path URL, di-decode (`+` menjadi spasi), `file` bila
kosong, dan bila tidak mengandung `.`, ditambah `.` dan subtipe tipenya
(`photo.jpeg` untuk JPEG). Dengan begitu SVG dinamai `logo.svg+xml`, nama
bertipe yang tidak dikenal, yang ditolak [pemeriksaan
nama](#nama-dan-tipe-konten): beri `fileName`. Nama yang kosong, `.`, atau
`..` setelah dibersihkan ditolak, seperti untuk file mana pun.

### Langsung ke S3
<!-- sha256:b4a089dbc2a2 -->

File besar tidak perlu melewati server: client meng-upload-nya ke bucket
dengan form presigned, lalu mengembalikan sebuah token, dan aplikasi
menambahkan file itu seperti file lainnya. Ini milik Daravel sendiri;
media library Spatie tidak punya upload langsung.

<!-- include: packages/daravel_medialibrary/test/guide_examples_test.dart#media-direct-upload -->
```dart
// routes/api.dart
void directUploadRoutes(Router router) {
  // 1. The client asks for a ticket for its file.
  router.post('/posts/{post}/uploads', (request) async {
    final data = await request.validate({
      'name': Rules.required().string().max(255),
      'size': Rules.required().integer().min(0),
    });
    final upload = await MediaLibrary.presignUpload(
      fileName: data.string('name'),
      size: data.integer('size'),
      disk: 's3',
    );
    return upload.toJson(); // method, url, fields, token, expires_at
  });

  // 2. It posts the file to the bucket with the form, then hands back the
  // token.
  router.post('/posts/{post}/attachments', (request) async {
    final post = await Post.findOrFail(request.param<int>('post'));
    final data = await request.validate({'token': Rules.required().string()});
    try {
      final media = await (await post.addMediaFromPresignedUpload(
        data.string('token'),
      )).toMediaCollection('attachments');
      return {'id': media.id, 'download': media.temporaryUrl()};
    } on FileCannotBeAdded catch (error) {
      // A token changed or expired, a file missing, too big, of a type
      // the collection refuses, or added already.
      return Response.json({'message': error.message}, status: 422);
    }
  });
}
```
<!-- /include -->

`MediaLibrary.presignUpload(fileName: ..., size: ..., disk: ...,
expiresIn: ...)` menolak `size` yang melebihi `MEDIA_MAX_FILE_SIZE`, dan
nama file yang ditolak `toMediaCollection`, dengan `FileCannotBeAdded`,
serta disk yang tidak bisa membuat form presigned (selain disk S3 dari
`daravel_s3`, atau disk `Storage.fake()` di dalam tes) dengan
`StorageException`. Tiketnya berisi:

- sebuah form (`url` dan `fields`, dikirim seperti di
  [Upload langsung](s3.md#membatasi-ukuran-form-post)) untuk key
  `_media_staging/<uuid>/<nama file>` dan tidak untuk key lain, yang
  diterima bucket sampai `expires_at` (15 menit secara default) dan hanya
  sampai `size` byte; file yang di-stage bersifat private, apa pun
  visibility disk-nya;
- sebuah `token`, ditandatangani dengan key yang diturunkan dari
  application key khusus untuk kegunaan ini: token itu menyebut disk,
  key, nama file, ukuran, dan waktu kedaluwarsa, yang bisa dibaca client
  tetapi tidak bisa diubahnya, dan tidak ada hal lain yang dibuat dengan
  application key (payload `Crypt`, cast terenkripsi dari aplikasi
  Laravel yang memakai key yang sama) yang diterima sebagai token. Token
  tetap berlaku setelah `APP_KEY` berganti selama key lama ada di
  `APP_PREVIOUS_KEYS`. `expiresIn` dibulatkan ke atas ke detik utuh, dan
  minimal 2 detik.

`addMediaFromPresignedUpload(token)` melempar `InvalidUploadToken`
(sebuah `FileCannotBeAdded`) untuk token yang diubah, dibuat dengan key
yang tidak dikenal, atau sudah kedaluwarsa menurut `Clock`; upload harus
ditambahkan sebelum kedaluwarsa, jadi beri `expiresIn` waktu yang cukup
untuk keduanya. `toMediaCollection` lalu:

- menyimpan media hanya di disk upload-nya: collection dengan
  `useDisk(...)` ke disk lain, atau argumen `disk` yang lain, ditolak;
  collection tanpa disk memakai disk upload-nya;
- menolak token yang sama untuk kedua kalinya: media memakai UUID
  upload-nya, yang dijaga unik oleh tabel `media`, sehingga dua request
  sekaligus pun hanya menambahkannya sekali; yang lain mendapat
  `FileCannotBeAdded`. Ini membutuhkan unique index pada `media.uuid`
  dari migration Daravel dan Spatie: tabel yang dibuat tanpanya tidak
  punya penjagaan seperti itu terhadap dua request sekaligus. Tabel yang
  di-upgrade dari Spatie v7 biasanya tidak memilikinya (upgrade v8
  menambahkan `uuid` sebagai `char(36)` nullable tanpa index): tambahkan
  unique index
  pada `media.uuid` sebelum memakai upload langsung. Setelah
  media itu dihapus,
  UUID-nya bebas lagi, dan sampai token kedaluwarsa, file yang dikirim
  lagi dengan form-nya bisa ditambahkan lagi;
- membaca ukuran dan 64 KiB pertama file yang di-stage: lebih banyak byte
  dari `size` atau `MEDIA_MAX_FILE_SIZE`, atau tipe (dibaca dari isinya,
  tidak pernah dari nama atau header) yang tidak diterima collection,
  ditolak;
- menyalinnya ke path media, disimpan dengan tipe yang dibaca dari isi
  file yang di-stage (objek yang di-stage memiliki tipe dari form-nya),
  dan memeriksa salinannya dengan cara yang sama, karena form masih
  berlaku dan file yang di-stage bisa diganti di antaranya: salinan
  bertipe lain ditolak, karena disimpan dengan tipe yang diperiksa
  sebelumnya; lalu menghapus file yang di-stage dan menjalankan atau
  mengantrekan konversinya.

Penolakan tidak meninggalkan baris maupun file media. File yang di-stage
tetap di tempatnya, begitu pula file yang di-upload dan tidak pernah
ditambahkan: beri bucket aturan lifecycle yang menghapus isi
`_media_staging/` (di bawah `root` disk, bila ada) setelah sehari. Token
tidak terikat pada user atau model; otorisasi kedua route seperti upload
lainnya.

## Membaca dan menghapus
<!-- sha256:61abbebc8b8e -->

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
`media.temporaryUrl()` adalah link ke file private yang berlaku selama
`MEDIA_TEMPORARY_URL_DEFAULT_LIFETIME` (5 menit), atau sampai
`expiration:`, seperti `getTemporaryUrl()` milik Spatie: untuk konversi
dengan `conversion: 'thumb'` (di disk konversi), dan dengan
`responseContentType:` atau `responseContentDisposition:` sebagai jawaban
disk S3. Disk tanpa temporary URL, seperti disk lokal, melempar
`StorageException`.
`getFirstMediaUrl` mengembalikan `useFallbackUrl(...)` collection, atau `''`,
saat collection kosong. `Media.setNewOrder([3, 1, 2])` memberi nomor urut
media sesuai urutan itu mulai dari 1 (atau dari argumen keduanya), seperti
`setNewOrder` milik Spatie.

`media.setAttr('file_name', 'nama-baru.jpg')` lalu `await media.save()`
juga mengganti nama berkas di disk-nya beserta konversinya, seperti Spatie.
Nama baru dibersihkan dan diperiksa seperti nama unggahan
(`FileCannotBeAdded`). Di dalam transaksi, berkas dengan nama lama baru
dihapus setelah commit. Query (`Media.query().where(...).update(...)`) dan
`saveQuietly()` hanya mengubah barisnya.

Setiap pembacaan di atas adalah satu query tersendiri, jadi satu halaman
berisi 20 model menjalankan 20 query. Muat relasi `media` bersama
halamannya, seperti Spatie membaca relasi `media` yang sudah dimuat:
`getMedia`, `hasMedia`, `getFirstMedia`, `getLastMedia`,
`getFirstMediaUrl`, dan `getFirstMediaPath` lalu menjawab dari relasi itu
tanpa query, diurutkan menurut kolom urutan, lalu id. Media tanpa kolom
urutan berada paling depan, seperti urutan SQLite dan MySQL; query di
PostgreSQL menaruhnya paling belakang (media library selalu mengisi kolom
itu).

<!-- include: packages/daravel_medialibrary/test/guide_examples_test.dart#media-page -->
```dart
final page = await Post.query().with_(['media']).paginate(perPage: 20);
final thumbs = [
  for (final post in page.items)
    await post.getFirstMediaUrl('cover', 'thumb'),
];
```
<!-- /include -->

Halaman ini menjalankan tiga query: post, jumlah totalnya, dan media-nya.
Halaman pertama yang tidak penuh hanya menjalankan dua, karena totalnya
sudah terlihat dari isinya. Dengan
`Model.automaticallyEagerLoad` aktif, pembacaan pertama pada model yang
mendeklarasikan relasi itu memuatnya untuk semua model dari query-nya
sekaligus; `withRelationshipAutoloading()` milik satu query tidak
terlihat oleh pembacaan ini, hanya pengaturan globalnya.

Menambah dan menghapus media lewat model (`toMediaCollection`,
`deleteMedia`, `clearMediaCollection`, `clearMediaCollectionExcept`,
`deleteAllMedia`) menjaga relasi yang sudah dimuat tetap mutakhir. Media
yang berubah dengan cara lain, lewat instance lain dari model atau lewat
`Media` itu sendiri, baru terlihat setelah `load(['media'])`; sampai saat
itu `clearMediaCollection` dan `clearMediaCollectionExcept` hanya
menghapus media yang ada di relasi, seperti di Spatie. Collection
single-file atau `onlyKeepLatest` menghitung media-nya di database,
seperti Spatie dengan model yang di-fresh, sehingga batasnya tetap
terjaga apa pun yang sudah dimuat.
Berkas yang baru ditambahkan selalu tinggal, juga bila `setOrder`
menempatkannya sebelum yang lain; dari yang lain, yang tinggal adalah yang
urutannya terakhir. Media yang masih menunggu berkasnya tidak dihitung, sebab
unggahannya bisa gagal: koleksi seperti itu lalu memuat satu berkas lebih
sampai berkas berikutnya ditambahkan.

## Konversi
<!-- sha256:2ad1ccab4020 -->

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
| `format(ImageFormat.png)` | PNG, GIF, BMP, atau TIFF sebagai ganti JPEG |
| `keepOriginalImageFormat()` | JPEG, PNG, dan GIF mempertahankan formatnya, WebP dan AVIF menjadi JPEG; dari file lain, `format` milik konversinya |
| `greyscale()`, `blur(10)` | Filter |

File JPEG, PNG, GIF, WebP, BMP, dan TIFF bisa dikonversi, setelah rotasi
EXIF-nya diterapkan. WebP dan AVIF tidak bisa ditulis: `package:image` tidak
memiliki encoder untuk keduanya.

Konversi berjalan di queue (`PerformConversionsJob`, di `MEDIA_QUEUE`),
kecuali konversi menyatakan `nonQueued()` atau
`QUEUE_CONVERSIONS_BY_DEFAULT=false`; di queue `sync` konversi langsung
berjalan. Pemrosesan gambar sendiri berjalan di worker dari pool
`Concurrency` milik framework, sehingga foto besar tidak menahan request
lain. Konversi sebuah media yang dibuat pada saat yang sama men-decode
file asli sekali, lalu masing-masing dibuat dari gambar itu, byte demi
byte sama seperti bila dibuat sendiri-sendiri: dalam pengukuran kami,
upload JPEG 24 MP dengan tiga konversi (`fit(Fit.crop, 300, 200)`,
`width(800)`, `width(1600)`) memakan 1,8 detik, bukan 4,3 detik, dengan
puncak memori proses 173 sampai 191 MiB, bukan 264 sampai 269 MiB. Delapan
upload seperti itu sekaligus memakan 7,9 detik, bukan 17,6 detik.
Puncaknya 494 sampai 576 MiB dalam satu putaran tiga proses dan 450 sampai
504 MiB dalam putaran lain, dibandingkan 463 sampai 485 MiB sebelumnya dan
435 sampai 476 MiB untuk kode yang sama dengan satu giliran per konversi:
rentangnya saling tumpang-tindih, dan penyebab puncak yang lebih tinggi
belum dipisahkan.

### Batas
<!-- sha256:d7d1f33468a3 -->

File berukuran satu megabyte bisa menyatakan 16 000 x 16 000 piksel:
men-decode-nya memakan waktu 2 detik dan memori 2 GiB. Karena itu ukuran
gambar dibaca lebih dulu dari header-nya, dan gambar yang menyatakan lebih
dari `MEDIA_MAX_IMAGE_PIXELS` piksel (40 juta) atau lebih dari
`MEDIA_MAX_IMAGE_FRAMES` frame (1 000) tidak di-decode. Konversinya gagal
dengan `ImageTooLargeException` (sebuah `ImageConversionException`) seperti
konversi lain yang gagal: file aslinya tetap tersimpan, konversi
`nonQueued()` membuat `toMediaCollection` melempar exception, dan konversi
di queue langsung menggagalkan job-nya, tanpa dicoba lagi. Begitu pula
`ImageConversionException` lain, termasuk file yang rusak: file yang sama
gagal dengan cara yang sama di setiap percobaan. `Error` yang dilempar
`package:image` pada sebuah file juga termasuk (`ImageLibraryException`,
dicatat sebagai warning beserta tipe error-nya), juga ketika decoder-nya
telah membungkus error itu dalam `ImageException` berisi `Invalid image
data: ...`. Kehabisan memori atau stack tidak, terbungkus begitu atau
tidak, dan job-nya dicoba lagi, bila error itu sampai ke konversi:
`package:image` menangkap sebagian error sendiri (saat membaca direktori
TIFF, GIF, EXIF, atau strip TIFF terkompresi), dan yang itu gagal seperti
file rusak. Penolakan `package:image` karena batas pikselnya sendiri, yang
baru tercapai saat decode (misalnya lebih dari empat sampel per piksel pada
TIFF), juga menjadi `ImageTooLargeException`; batas yang disebutnya selain
`MEDIA_MAX_IMAGE_PIXELS` (frame JPEG sebuah tile TIFF yang lebih besar
daripada tile-nya) berarti file rusak.
Antrean giliran yang penuh (`ConversionQueueFullException`)
atau konversi yang melewati `MEDIA_CONVERSION_TIMEOUT` dicoba lagi sesuai
jumlah percobaan job-nya.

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
  pula EXIF sebuah TIFF atau WebP;
- direktori TIFF, atau EXIF di JPEG atau WebP, beserta nilainya berjumlah
  lebih dari byte yang memuatnya, dengan kelonggaran 64 KiB: direktori
  itu berbagi nilai. EXIF dibaca seperti `package:image` membacanya:
  EXIF file TIFF dari awal file, chunk EXIF WebP, dan setiap segmen APP1
  berisi EXIF yang dibaca decoder JPEG, di file maupun di tile JPEG
  sebuah TIFF; setiap entri di posisi tempat pembaca berhenti
  setelah entri sebelumnya (8 byte setelahnya untuk tipe yang tidak
  dikenal), direktori EXIF, GPS, dan interoperabilitas diikuti sampai
  akhir byte, dan direktori dari segmen JPEG sebelumnya dibaca lagi dari
  setiap segmen sesudahnya, karena pembaca menyimpannya; nilai yang
  dibaca segmen-segmen sebuah stream dihitung terhadap byte segmen-segmen
  itu;
- direktorinya memuat lebih dari 65 536 entri, atau EXIF-nya begitu
  seperti pembaca EXIF membacanya, setiap sub-direktori yang dicobanya
  ikut dihitung satu: EXIF WebP dihitung sekali untuk setiap frame, EXIF
  JPEG di semua segmennya dan semua tile sebuah TIFF, dua kali untuk JPEG
  yang di-decode dua kali oleh decoder;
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

Di dalam batas piksel pun, sisi yang panjang tetap memakan waktu, karena
decode dan penulisan berjalan baris demi baris: PNG berukuran
1 x 40 000 000 piksel memakan sekitar 20 detik. Karena itu gambar dengan
sisi lebih dari 65 535 piksel (batas terbesar yang dapat ditampung JPEG
atau GIF) tidak dikonversi, baik yang dinyatakan file maupun yang akan
dibuat konversi (`ImageTooLargeException`, sebelum gambar itu di-decode
atau dibuat). JPEG progresif melewati frame-nya sekali untuk setiap scan,
sehingga file kecil dengan banyak scan lama di-decode: JPEG dengan scan
lebih banyak daripada yang diizinkan ukurannya, paling banyak 16 kali
`MEDIA_MAX_IMAGE_PIXELS` piksel yang di-scan, ditolak sebelum di-decode.
Setiap scan menghitung blok 8 x 8 dari komponen yang disebut header-nya,
sebanyak komponen itu disebut, masing-masing dibulatkan ke MCU utuh
seperti susunan decoder, dan paling sedikit blok gambar itu: 16 scan untuk
gambar abu-abu 40 MP, 64 untuk 10 MP. Scan atas ketiga komponen foto 4:2:0
dihitung satu setengah kali pikselnya, sehingga foto 40 MP dengan 10 scan
progresif libjpeg muat; JPEG progresif CMYK dengan 18 scan libjpeg
melewati pikselnya 24 kali, dan muat sampai sekitar 26,7 MP. Dengan
restart interval, decoder melewati setiap MCU dalam satu interval berapa
pun ukuran frame-nya, sehingga setiap scan menghitung MCU-nya dibulatkan
ke atas ke interval utuh; pada file sungguhan kelebihannya kurang dari
satu interval. JPEG baseline yang di-decode dua kali oleh decoder (scan
kedua setelah scan pertama atas semua komponen) menghitung scan pertamanya
sekali lagi dan frame-nya sebagai tiga scan. Scan AC JPEG progresif yang
rentang spektralnya melewati 63 koefisien sebuah blok (tabel decoder
sampai koefisien ke-79) menghitung bloknya sebanyak itu dibagi 63: scan
dari koefisien ke-1 sampai ke-79 dihitung 79/63 kali. Segmen-segmen
dibaca sekali, berurutan, seperti decoder membacanya, sehingga isinya
(thumbnail EXIF, komentar) dilewati; setelah marker yang tidak dikenal
decoder, pembacaan mundur tiga byte di tempat decoder mundur (bila segmen
itu berakhir dengan sesuatu yang terbaca sebagai marker) dan berhenti di
tempat decoder akan gagal, dan berhenti di akhir gambar: yang
mengikutinya (video dari motion photo, gambar kedua) tidak dihitung.
Tabel Huffman yang nilainya melewati akhir segmennya, yang akan dibaca
decoder dari byte sesudahnya (2 MB tabel semacam itu memakan sekitar 6
detik), menggagalkan konversi sebagai file rusak
(`ImageConversionException`) sebelum di-decode. Waktu pemeriksaan sebuah
file sebanding dengan ukurannya: satu megabyte segmen yang dibuat agar
lambat dibaca memakan jauh di bawah satu detik dalam pengukuran kami. JPEG progresif dari
kamera dan encoder memiliki 5 sampai 12 scan. TIFF berkompresi JPEG
menyimpan satu stream JPEG di setiap tile atau strip-nya, yang di-decode
`package:image` dengan paling banyak 100 scan masing-masing: scan-nya
dihitung dengan cara yang sama, masing-masing pada frame-nya sendiri
(paling banyak sebanyak piksel tile, batas yang dipakai decoder-nya), dan
berbagi satu anggaran itu untuk seluruh file. Frame setiap tile dihitung
tiga scan lagi, karena decode menyusun, mentransformasi, dan menulis semua
bloknya sekali, dan frame tile-tile itu dijumlahkan sedangkan file JPEG
hanya punya satu: 13 scan frame progresif abu-abu seukuran tile muat,
sedangkan file JPEG mendapat 16. Tile yang terletak di luar byte yang
diberikan, dan tile yang byte-nya berjumlah lebih dari isi file (tile yang
berbagi byte), ditolak sebelum dihitung. `convertImage` dan
`convertImageSync` yang diberi view atas sebagian buffer yang lebih besar
men-decode salinannya, karena `package:image` membaca sebagian strip
(deflate, JPEG) dari buffer di belakang byte yang diberikan.

Konversi menyimpan metadata yang ditulis `package:image`: konversi JPEG
menyimpan EXIF file asli, termasuk posisi GPS-nya, dan profil ICC-nya,
konversi TIFF menyimpan EXIF-nya, konversi PNG menyimpan profil ICC-nya;
GIF dan BMP tidak menyimpan apa pun. Thumbnail dari TIFF 10 MB berisi
nilai tag menjadi JPEG 9,9 MB.

Satu isolate mengonversi paling banyak `MEDIA_MAX_CONCURRENT_CONVERSIONS`
media sekaligus (2), masing-masing dalam satu giliran untuk semua
konversinya yang dibuat saat itu; sisanya menunggu giliran. Satu media
adalah satu giliran, sehingga sebuah upload menunggu semua konversi setiap
media di depannya, bukan satu konversi dari masing-masing.
`activeImageConversions` memberi tahu berapa giliran yang sedang berjalan.
Dengan `serve --isolates=N` setiap isolate menghitungnya sendiri, sehingga
N isolate bisa menjalankan 2 x N giliran sekaligus.

Satu giliran menyimpan gambar asli yang sudah di-decode dan konversi yang
sedang dibuat darinya. `greyscale()` dan `blur()` mengubah gambar yang
diberikan kepadanya, sehingga konversi yang menjalankan salah satunya pada
gambar asli itu sendiri, sebelum ada langkah yang membuat gambar baru
(resize, potongan, atau kanvas), dijalankan setelah konversi lain dari
media yang sama, pada gambar asli. Bila sebuah media punya beberapa
konversi seperti itu, masing-masing kecuali yang terakhir dijalankan
bekerja pada salinan gambar asli, sehingga selama konversi itu berjalan
gilirannya menyimpan gambar asli dua kali. File tetap ditulis sesuai
urutan konversi didefinisikan, dan konversi yang gagal tetap menghentikan
konversi yang didefinisikan sesudahnya dan membiarkan konversi yang
didefinisikan sebelumnya tertulis, mana pun yang berjalan lebih dulu.
Memori satu giliran bisa terpakai `MEDIA_MAX_CONCURRENT_CONVERSIONS` kali
lipat: di 1.28, ketika setiap konversi mendapat giliran sendiri, dua file
TIFF tadi pada kedua batas sekaligus memakan 1 155 MiB pada puncaknya.
Satu giliran membuat satu konversi setiap kali dari gambar asli yang sudah
di-decode, seperti setiap giliran itu dulu, dan giliran yang menyalin
gambar aslinya untuk filter kedua menyimpan salinan itu sebagai tambahan;
ini belum diukur ulang.

Giliran yang menunggu dilayani dalam dua jalur. Jalur mendesak berisi
konversi yang sedang ditunggu seseorang: konversi `nonQueued()` dari
sebuah upload, yang ditunggu `toMediaCollection`, dan
`MediaLibrary.performConversions` yang dipanggil aplikasi (kecuali
aplikasi memberikan `urgent: false`), serta konversi yang di-queue dari
sebuah upload yang dijalankan queue `sync` selagi upload itu ditunggu (di
dalam transaksi dengan `QUEUE_AFTER_COMMIT`, saat transaksi itu
di-commit). Jalur latar berisi `PerformConversionsJob` lainnya dan
`media:regenerate`. Setiap jalur dilayani sesuai urutan datang, dan
giliran bebas berikutnya diberikan ke jalur mendesak, tetapi selama ada
giliran latar yang menunggu, paling banyak empat giliran mendesak
berturut-turut boleh mendahuluinya: giliran kelima diberikan ke giliran
latar yang paling lama menunggu. Arus upload yang terus-menerus
memperlambat `media:regenerate`, tetapi tidak bisa menghentikannya.
Panggilan `convertImage` mengambil giliran mendesak.

`MEDIA_CONVERSION_MAX_QUEUE` (64) membatasi jumlah giliran yang boleh
menunggu di satu isolate: lewat dari itu konversi sebuah media langsung
gagal dengan `ConversionQueueFullException`, konversi upload sebelum
upload itu disimpan (lihat di bawah), konversi media yang sudah tersimpan
sebelum file aslinya dibaca. `none` (atau 0) berarti tanpa batas, sehingga
setiap media menunggu gilirannya seperti di 1.28. Di kode, batasnya adalah
`MediaLibraryConfig(maxQueuedConversions:)`: null berarti tanpa batas,
sedangkan 0 adalah batas yang tidak membiarkan satu giliran pun menunggu.
Panggilan `convertImage` yang menunggu ikut dihitung, karena gambarnya
tersimpan di memori seperti file asli media yang menunggu, tetapi
panggilan itu sendiri tidak pernah ditolak: ia tidak punya pengaturan
sendiri, dan di 1.28 juga tidak ditolak. `MEDIA_CONVERSION_TIMEOUT` (dalam
detik; default-nya 120, 0 untuk tanpa batas) membatasi konversi satu
media setelah konversi itu mendapat gilirannya (termasuk menunggu worker
dari pool framework, tetapi tidak termasuk menunggu giliran, yang
dibatasi `MEDIA_CONVERSION_MAX_QUEUE`): lewat dari itu konversi gagal
dengan `TimeoutException`, dan worker yang sedang mengonversi dihentikan
(isolate-nya di-kill, dan isolate baru menggantikannya). Batas ini adalah
pengaman untuk file yang decode-nya lama dengan cara yang tidak terduga
oleh pemeriksaan di atas. Dua menit adalah sekitar 30 kali waktu konversi
satu media pada `MEDIA_MAX_IMAGE_PIXELS` default dalam pengukuran kami
(2,5 sampai 3,7 detik untuk tiga sampai lima konversi foto 40 MP);
naikkan bersama batas piksel, atau pakai 0 untuk tanpa batas, seperti di
1.29. Di kode, batasnya adalah `MediaLibraryConfig(conversionTimeout:)`,
dengan null untuk tanpa batas. Panggilan `convertImage` tidak punya batas
waktu. Job konversi yang diantrekan boleh berjalan satu menit lebih lama dari
batas itu, untuk menunggu giliran dan menulis berkas, dan satu jam bila tanpa
batas; `queue:work --timeout` didahulukan. Dengan default itu 180 detik, di atas
`QUEUE_RETRY_AFTER` yang 90, jadi setiap worker mencatat satu peringatan (`may run
for 180s`). Job itu tidak berjalan dua kali karenanya, sebab worker menjaga
reservasinya; agar peringatannya hilang, setel `QUEUE_RETRY_AFTER` di atasnya,
misalnya 200. Karena menunggu giliran hanya dibatasi antrean, upload
`nonQueued()` di belakang file-file yang masing-masing berjalan sampai
timeout menunggu semuanya, dua sekaligus: dengan default sampai 32 x 120
detik, sekitar satu jam. `HTTP_REQUEST_TIMEOUT` (default 30 detik)
menjawab request sebelum itu, sementara konversinya tetap menunggu
gilirannya.

Konversi yang terlambat gagal seperti konversi lain yang gagal: file asli
tetap tersimpan, konversi `nonQueued()` membuat `toMediaCollection`
melempar exception, dan konversi yang di-queue menggagalkan percobaan
job-nya itu. Konversi yang ditolak gagal dengan cara yang sama, tetapi
upload diperiksa sebelum apa pun darinya disimpan: jika konversi yang
dibuat saat upload ditambahkan (konversi `nonQueued()`-nya, dan konversi
yang di-queue jika koneksi queue default-nya `sync`) akan mendapati
antrean penuh, `toMediaCollection` melempar `ConversionQueueFullException`
sebelum baris dan file media ditulis, dan sebelum batas ukuran collection
menghapus media yang lebih lama. Upload yang lolos pemeriksaan itu tidak
ditolak lagi sesudahnya: konversi itu lalu menunggu giliran berapa pun
giliran yang sedang menunggu, sehingga hanya upload yang sudah lolos
pemeriksaan, dan panggilan `convertImage`, yang tidak pernah ditolak, yang
bisa membuat antrean melewati batasnya. Upload yang sudah lolos dan
menunggu commit (`QUEUE_AFTER_COMMIT`) termasuk di antaranya. Apakah
konversi yang di-queue dijalankan saat upload ditambahkan dibaca dari
koneksi queue default: `Queue.route` untuk `PerformConversionsJob` ke
koneksi lain tidak terlihat, dan worker queue menjalankan job yang
ditandai untuk queue `sync` seperti job lain. Dalam request,
`ConversionQueueFullException` dijawab `503 Service Unavailable` dengan
`Retry-After` 1 sampai 3 detik, seperti antrean hashing yang penuh
(`HashingSaturatedException`); 503 dari sebuah upload berarti tidak ada
apa pun darinya yang disimpan, dan client bisa mengirimnya lagi. Media
library Spatie tidak punya kedua pengaturan ini (satu-satunya timeout-nya,
`ffmpeg_timeout`, untuk thumbnail video): di sana jumlah worker PHP yang
membatasi konversi. Dengan dua giliran, dari 64 media foto 24 MP dengan
tiga konversi yang menunggu, media terakhir menunggu sekitar satu menit;
setiap media yang menunggu menyimpan file aslinya di memori.

## Command
<!-- sha256:5ca189db1099 -->

| Command | Fungsinya |
| :-- | :-- |
| `media:regenerate [modelType] [--ids=1,2] [--only=thumb] [--only-missing]` | Membuat ulang konversi setelah definisinya berubah |
| `media:clean [--disk] [--dry-run] [--force]` | Menghapus konversi yang tidak lagi didefinisikan model dan direktori media tanpa baris; di production hanya dengan `--force` |

`media:clean` boleh dijalankan saat berkas sedang ditambahkan. Sebuah direktori
hanya dihapus bila namanya adalah id yang tidak dimiliki baris `media` mana
pun, apa pun disk yang disebut baris itu, dan bentuknya seperti direktori
pustaka ini: tepat satu berkas, dan di sampingnya hanya `conversions` dan
`responsive-images` milik Spatie. Direktori dengan berkas yang ditulis dalam
satu jam terakhir juga dibiarkan, sebab baris dari unggahan di dalam transaksi
belum terlihat sebelum commit; dijalankan berikutnya baru dihapus. Setiap
direktori tanpa baris yang dibiarkan dicetak sebagai `Left`, beserta alasannya.
Konversi pada disk tersendiri (`conversions_disk`) tidak punya berkas di
sampingnya, jadi sisanya di sana dihapus dengan tangan.

> **Direktori aplikasi lain yang bentuknya persis seperti direktori pustaka ini
> ikut dihapus.** `2024/report.pdf`, sendirian di `2024/`, bagi perintah ini
> adalah media yang barisnya sudah tidak ada. Pada disk yang juga berisi selain
> media, beri pustaka ini direktori sendiri dengan `MEDIA_PREFIX` sejak awal
> (berkas yang sudah ada tidak ikut pindah), atau disk sendiri, dan lihat dulu
> hasil `--dry-run`.

## Pengaturan
<!-- sha256:d8f91d277e36 -->

| Variabel | Default | |
| :-- | :-- | :-- |
| `MEDIA_DISK` | `public` | Disk untuk collection yang tidak memilih disk |
| `MEDIA_MAX_FILE_SIZE` | `10485760` | Ukuran file terbesar, dalam byte |
| `MEDIA_MAX_IMAGE_PIXELS` | `40000000` | Jumlah piksel terbanyak yang boleh dinyatakan gambar untuk konversinya, dihitung sebagai RGBA 8-bit |
| `MEDIA_MAX_IMAGE_FRAMES` | `1000` | Jumlah frame terbanyak yang boleh dimiliki gambar untuk konversinya |
| `MEDIA_MAX_CONCURRENT_CONVERSIONS` | `2` | Media yang dikonversi satu isolate sekaligus ([Batas](#batas)) |
| `MEDIA_CONVERSION_MAX_QUEUE` | `64` | Giliran konversi yang boleh menunggu di satu isolate; `none` untuk tanpa batas |
| `MEDIA_CONVERSION_TIMEOUT` | `120` | Detik yang boleh dipakai konversi satu media setelah mendapat gilirannya; 0 untuk tanpa batas |
| `MEDIA_QUEUE` | queue default | Queue untuk job konversi |
| `QUEUE_CONVERSIONS_BY_DEFAULT` | `true` | Konversi tanpa `nonQueued()` dijalankan di queue |
| `MEDIA_PREFIX` | tidak ada | Direktori di depan setiap direktori media |
| `MEDIA_VERSION_URLS` | `false` | Menambahkan `?v=<updated_at>` ke URL |
| `MEDIA_DOWNLOADER_ALLOW_HTTP` | `false` | `addMediaFromUrl` juga mengunduh URL `http://` |
| `MEDIA_DOWNLOADER_CONNECT_TIMEOUT` | `10` | Detik untuk membuka tiap koneksi `addMediaFromUrl`, termasuk handshake TLS-nya |
| `MEDIA_DOWNLOADER_TIMEOUT` | `30` | Detik yang boleh dipakai satu unduhan `addMediaFromUrl` seluruhnya |
| `MEDIA_TEMPORARY_URL_DEFAULT_LIFETIME` | `5` | Menit berlakunya `media.temporaryUrl()` tanpa `expiration` |
| `MEDIA_CHECK_NAME_MATCHES_CONTENT` | `true` | Menolak file yang nama dan isinya tidak sepakat bila salah satunya halaman atau XML ([Nama dan tipe konten](#nama-dan-tipe-konten)) |

## Media Laravel
<!-- sha256:e712bf47ea7f -->

`bench/interop/medialibrary.sh` menjalankan Laravel 12 dengan
spatie/laravel-medialibrary 11.23 dan Daravel di satu database SQLite dan
satu disk public. Migration Spatie membuat tabelnya; masing-masing membaca
baris, custom property, dan konversi (ukuran sama) dari sisi lain,
menyajikannya di URL yang sama, dan menghapusnya beserta file-nya.
`model_type` sebuah model adalah morph class-nya (`App\Models\Post` secara
default, atau alias `Relation.morphMap()`), sama seperti yang disimpan
Laravel.

## Padanan Laravel
<!-- sha256:a5abb66a7a44 -->

Bagian lain dari Laravel yang ikut didukung, beserta API yang bisa dicari di pub.dev.

| Laravel | Daravel | API | Catatan |
| :-- | :-- | :-- | :-- |
| `php artisan media-library:regenerate` | `dartisan media:regenerate` | `MediaRegenerateCommand` |  |
| `php artisan media-library:clean` | `dartisan media:clean` | `MediaCleanCommand` |  |
