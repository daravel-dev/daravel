<!-- source: upgrading.md sha256:3ed3aa600c78 -->
# Upgrade ke 1.28

Halaman ini untuk aplikasi yang berjalan di Daravel 1.27.x dan akan pindah
ke 1.28. Isinya perubahan yang paling mungkin menghentikan aplikasi seperti
itu atau mengubah perilakunya, dari yang paling berat, beserta apa yang
perlu dilakukan untuk masing-masing. Ini bukan daftar lengkap: daftar
lengkapnya ada di
[changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).
`dartisan upgrade` memindahkan paket-paketnya
([dartisan](dartisan.md#upgrade)); baca butir 1 dan 2 sebelum
menjalankannya, karena keduanya perlu ditangani lebih dulu.

## Daftar periksa

### 1. Dart 3.14 atau lebih baru

Setiap paket 1.28 mensyaratkan Dart SDK `^3.14.0`, yang dibawa Flutter 3.50
atau lebih baru; 1.27 mensyaratkan `^3.13.0`. Pada SDK yang lebih lama,
`dart pub get` untuk `pubspec.yaml` yang meminta 1.28 gagal: version solving
berhenti dengan pesan yang menyebut versi SDK yang disyaratkan paket.
Upgrade SDK lebih dulu, beserta semua tempat yang mengunci versinya:
`.fvmrc`, tag image `dart:<versi>` di `Dockerfile`, dan `sdk:` pada job CI.
`environment: sdk` di `pubspec.yaml` aplikasi sendiri boleh tetap seperti
semula.

### 2. MySQL dan MariaDB: koneksi memakai UTC

Yang terdampak: aplikasi di MySQL atau MariaDB yang server database-nya
berada di zona waktu selain UTC, dan yang tidak men-set `DB_TIMEZONE` (zona
waktu yang diminta setiap koneksi ke server). Di 1.27 koneksi mengikuti zona
server; di 1.28 zonanya `+00:00`. Tidak ada yang gagal: nilai `TIMESTAMP`
yang ditulis sebelum upgrade (`created_at` dan `updated_at` adalah kolom
seperti itu pada tabel yang dibuat dengan `timestamps()`) terbaca bergeser
sebesar offset server, dan nilai baru menyimpan waktu sebenarnya. Sebelum
aplikasi dijalankan di 1.28, set `DB_TIMEZONE` ke jawaban
`SELECT @@session.time_zone` pada koneksi yang tidak men-set zona waktu
(sering kali `SYSTEM`), sehingga semuanya tetap seperti semula, atau
perbaiki baris yang sudah tersimpan seperti dijelaskan di
[Zona waktu session](database.md#zona-waktu-session). Bila `DB_TIMEZONE`
sudah di-set, atau server berada di UTC, tidak ada yang berubah.

### 3. Pengaturan TLS database diperiksa

`DB_SSLMODE` mengatur TLS antara aplikasi dan server database, dan
`DB_SSLROOTCERT` menunjuk file CA yang menandatangani sertifikat server.

Di PostgreSQL:

- `DB_SSLMODE` selain `disable`, `allow`, `prefer`, `require`, `verify-ca`,
  atau `verify-full` (misalnya `required`) menghentikan boot dengan
  `ConfigException`, `DB_SSLMODE "required" is not a PostgreSQL SSL mode`.
  Versi 1.27 tersambung tanpa TLS. Itu berlaku untuk koneksi default;
  koneksi lain gagal dengan cara yang sama saat pertama dipakai.
- `require` bersama `DB_SSLROOTCERT` juga menghentikan boot: pakai
  `verify-full`, atau `require` tanpa `DB_SSLROOTCERT`.
- `verify-ca`, yang di 1.27 tidak dienkripsi, sekarang dienkripsi serta
  memeriksa sertifikat dan nama host, seperti `verify-full`.
- Mode dibaca tanpa membedakan huruf besar-kecil dan dengan `_` sebagai
  `-`: `REQUIRE` dan `verify_full`, yang di 1.27 tersambung tanpa TLS,
  sekarang dienkripsi, dan `verify_full` memeriksa sertifikat.

Di MySQL dan MariaDB:

- `verify-full`, `verify-ca`, dan `VERIFY_IDENTITY` tidak memeriksa apa pun
  di 1.27: seperti setiap mode selain `disable`, koneksinya dienkripsi dan
  sertifikatnya tidak dilihat. Sekarang ketiganya memeriksa bahwa sertifikat
  berantai ke root yang dipercaya sistem atau ke CA di `DB_SSLROOTCERT`
  atau `MYSQL_ATTR_SSL_CA`, dan bahwa sertifikat itu menyebut `DB_HOST`.
  Koneksi gagal dengan `HandshakeException` bila server memakai sertifikat
  yang dibuat MySQL atau MariaDB saat pertama kali dijalankan, sertifikat
  dari CA yang tidak disebut sistem maupun pengaturan tadi, atau sertifikat
  yang tidak menyebut `DB_HOST`. Berikan CA-nya, sambungkan dengan nama yang
  ada di sertifikat, atau pakai `require` tanpa CA, yang mengenkripsi tanpa
  memeriksa seperti di 1.27.
- CA di `DB_SSLROOTCERT` atau `MYSQL_ATTR_SSL_CA`, yang tidak dibaca 1.27,
  sekarang menyalakan pemeriksaan itu juga bila dipakai bersama `require`,
  `REQUIRED`, dan `PREFERRED`. Bila `DB_SSLMODE` tidak di-set, CA itu
  menyalakan TLS, yang di 1.27 mati, sekaligus pemeriksaannya.
- `DB_SSLMODE` yang di-set tetapi kosong, `DISABLED`, dan `disable` yang
  ditulis dengan huruf besar-kecil lain (`DISABLE`) berarti TLS tanpa
  pemeriksaan di 1.27, yang mengenkripsi untuk setiap nilai selain
  `disable`. Sekarang nilai-nilai itu berarti tanpa TLS, kecuali nilai
  kosong bersama CA, yang menyalakan TLS dengan pemeriksaan seperti nilai
  yang tidak di-set. Bila TLS sekarang mati, server atau akun yang
  mewajibkan TLS menolak koneksinya, dan yang lain menerimanya tanpa
  enkripsi: set `require` agar tetap dienkripsi.

Tabel di [TLS ke server database](database.md#tls-ke-server-database)
memuat setiap mode.

### 4. Satu statement per `DB.statement`

Di SQLite, MySQL, dan MariaDB, `DB.statement` dan `DB.insertGetId` tanpa
binding dulu menjalankan setiap statement di dalam SQL-nya, begitu juga
`DB.select` tanpa binding di MySQL dan MariaDB; sekarang statement kedua
ditolak dan tidak ada yang dijalankan. Pemanggilan itu
melempar `QueryException`: di SQLite, `previous`-nya adalah
`MultipleStatementsException`
(`SQLite refused SQL holding several statements; run a script with DB.unprepared.`),
di MySQL dan MariaDB isinya syntax error dari server (1064). Yang paling
sering terkena adalah migrasi atau seeder yang menjalankan skrip dalam satu
panggilan: jalankan skrip itu dengan `DB.unprepared(sql)`, yang tidak
mem-bind apa pun, jadi jangan masukkan input ke SQL-nya. `;` di akhir bukan
statement kedua. Lihat
[Satu statement per panggilan, dan skrip](database.md#satu-statement-per-panggilan-dan-skrip).

### 5. Dashboard tertutup di luar `APP_ENV=local`

Pulse (`daravel_pulse`) dan log viewer (`daravel_log_viewer`) menjawab `403`
di setiap environment selain `local`, termasuk `testing`, sampai sebuah gate
(`viewPulse`, `viewLogViewer`) atau callback (`Pulse.auth`,
`LogViewer.auth`) mengizinkan request-nya.

Middleware saja tidak lagi membukanya: `withPulse(middleware: ['auth'])`
sekarang menjawab `403` kepada pengguna yang sudah masuk (request tanpa
pengguna tetap mendapat `401` dari `auth`), begitu juga
`withLogViewer(middleware: ['auth', 'can:view-logs'])` dari panduan log
viewer sebelumnya, yang nama gate-nya berbeda. Pulse di belakang
`['auth', 'can:viewPulse']` dengan gate itu sudah didefinisikan tetap
berjalan seperti sebelumnya.

Definisikan gate yang diminta paketnya, misalnya
`gate.define('viewLogViewer', (user, args) => user is User && user.isAdmin)`,
atau pasang callback di dalam `createApp` untuk aplikasi tanpa session. Test
yang membuka dashboard memasang callback (`Pulse.auth((request) => true)`)
dan menghapusnya di `tearDown` (`Pulse.auth(null)`). Lihat "Siapa yang boleh
melihat" untuk [Pulse](pulse.md#siapa-yang-boleh-melihat) dan
[log viewer](log-viewer.md#siapa-yang-boleh-melihat).

### 6. JWT tanpa `exp` ditolak

Guard JWT sekarang mewajibkan klaim `exp` (waktu kedaluwarsa): token
bertanda tangan tanpa klaim itu, yang diterima 1.27 dan tidak pernah
kedaluwarsa, dijawab `401` seperti token tidak sah lainnya. Token yang
diterbitkan guard (`Auth.issueJwt`) sejak dulu memuat `exp`, jadi ini
menyangkut token yang ditandatangani di tempat lain: oleh layanan lain, atau
oleh kode Anda sendiri tanpa `exp`. Minta penerbitnya menambahkan `exp`,
atau kosongkan `JWT_REQUIRED_CLAIMS` agar token seperti itu diterima lagi;
saat boot muncul peringatan tentang hal itu di produksi.
`JWT_REQUIRED_CLAIMS` memuat klaim yang wajib ada di setiap token, dipisah
koma, dan bernilai `exp` bila tidak di-set. `exp`, `nbf`, atau
`iat` yang bukan angka selalu ditolak, apa pun pengaturannya. Lihat
[JWT](auth.md#jwt).

### 7. Body JSON dan form di atas 1 MiB

Yang terdampak: aplikasi tanpa `BodyLimitsMiddleware` di middleware
global-nya; proyek yang dibuat `dartisan new` memilikinya dan sudah memakai
batas ini. Tanpa middleware itu, body JSON atau
`application/x-www-form-urlencoded` di atas 1 MiB, yang di 1.27 dibaca
sampai `HTTP_MAX_BODY` (50 MiB), ditolak dengan `413`
(`The POST data is too large.`). Naikkan batasnya dengan
`HTTP_MAX_JSON_BODY` atau `HTTP_MAX_FORM_BODY` (dalam byte; `0` membaca
sampai `HTTP_MAX_BODY` seperti sebelumnya), atau untuk satu route dengan
`.bodyLimit(bytes)`; [Konfigurasi](configuration.md#variabel-umum) memuat
daftar variabelnya. Body JSON yang bersarang 512 tingkat atau lebih dibaca
sebagai input kosong, sehingga rule `required` menjawab `422`;
`HTTP_JSON_MAX_DEPTH` mengatur kedalaman itu.

### 8. Nama publik baru bisa bentrok dengan nama Anda

1.28 menambah banyak nama publik ke `package:daravel` dan paket lainnya,
di antaranya `Field`, `Patch`, `Channels`, `Ability`, dan `Mw`. File yang
meng-import class Anda dengan salah satu nama itu, dan meng-import paketnya
tanpa prefix, tidak lagi bisa dikompilasi di tempat nama itu dipakai:
`ambiguous_import`,
`The name 'Patch' is defined in the libraries ...`. Sembunyikan nama milik
paket di file itu (`import 'package:daravel/daravel.dart' hide Patch;`) atau
ganti nama class Anda. Class yang dideklarasikan di file yang memakainya
tidak bentrok. Changelog mencantumkan setiap nama baru di bawah "Upgrading
can change what an application sees" ([Versioning](releases.md#versioning)).

### 9. Gambar besar tidak mendapat konversi

Yang terdampak: aplikasi yang mengonversi gambar dengan
`daravel_medialibrary`. Gambar tidak lagi dikonversi bila header-nya
menyatakan lebih dari 40 juta piksel (`MEDIA_MAX_IMAGE_PIXELS`, dihitung
sebagai RGBA 8-bit, sehingga PNG RGBA 16-bit dihitung dua kali) atau lebih
dari 1 000 frame (`MEDIA_MAX_IMAGE_FRAMES`), bila metadatanya melewati
batas yang dicantumkan di [Batas](medialibrary.md#batas), atau bila
gambarnya bukan JPEG, PNG, GIF, WebP, BMP, atau TIFF. Foto ukuran penuh
kamera 45 MP, atau mode 48 MP sebuah ponsel, berada di atas bawaannya.
File aslinya tetap tersimpan; konversi `nonQueued()` membuat
`toMediaCollection` melempar exception (`ImageTooLargeException` untuk
ukuran atau metadata yang melewati batas, `ImageConversionException` untuk
yang lain), dan konversi yang di-queue menggagalkan job-nya. Ukuran di
bawah 1 pada `width()`, `height()`, `fit()`, atau `crop()` juga
menggagalkan konversi. Naikkan `MEDIA_MAX_IMAGE_PIXELS` atau
`MEDIA_MAX_IMAGE_FRAMES` bila gambar seperti itu memang diharapkan; memori
ikut bertambah. Satu isolate menjalankan paling banyak dua konversi
sekaligus (`MEDIA_MAX_CONCURRENT_CONVERSIONS`), di worker `Concurrency`
milik framework, yang dipakai bersama dengan task aplikasi.
`daravel_medialibrary` membutuhkan `image` 4.13.1 atau lebih baru.

## Yang juga perlu diketahui

- Boot juga berhenti (`ConfigException`) bila `METRICS_TOKEN` di-set tetapi
  kosong, bila `BCRYPT_ROUNDS` di luar 4 sampai 31, dan bila sebuah guard
  didaftarkan dengan nama selain namanya sendiri atau dengan nama guard
  yang sudah terdaftar.
- Header request punya batas: `431` untuk satu header di atas 16 KiB, lebih
  dari 32 KiB seluruhnya, atau lebih dari 100 header
  (`HTTP_MAX_HEADER_LINE_BYTES`, `HTTP_MAX_HEADER_BYTES`,
  `HTTP_MAX_HEADERS`; `0` untuk tanpa batas), lihat
  [Konfigurasi](configuration.md#variabel-umum).
- [Validasi](validation.md) memutuskan lebih banyak kasus seperti Laravel:
  `required_if:qty,5` berlaku untuk `'05'` dan `5.0`, `confirmed` gagal
  untuk `1234` terhadap `'1234'`, `distinct` menganggap `1` dan `1.0`
  duplikat, `boolean:strict` hanya menerima `true` dan `false`, dan `email`
  menerima `user@localhost`.
- String `unique:` dan `exists:` menerapkan syarat where `column,value` yang
  menyusul argumennya, seperti Laravel (`exists:users,id,active,1`); 1.27
  mengabaikannya, jadi rule seperti itu sekarang bisa gagal di tempat yang
  dulu lulus. Kolom tanpa nilainya (`exists:users,id,active`) menjadi
  `ArgumentError` saat request atau test memvalidasi dengannya; `dartisan
  lint` melaporkan string seperti itu.
- `email:dns`, `email:filter`, dan mode `email` lainnya diterima lalu
  diabaikan di 1.27. Sekarang mode itu berlaku, dengan `email:dns`
  memeriksa domainnya, kecuali `email:spoof`, yang melempar
  `UnsupportedError` saat rule dibangun: request yang memvalidasi dengannya
  sekarang gagal.
- `queue:clear` membutuhkan `--force` bila `APP_ENV=production`: tanpa flag
  itu perintahnya sekarang tidak menghapus apa pun dan keluar dengan 1.
- `sum()` tanpa baris bernilai `0`, bukan `null`.
- `where(column, '!=', null)` sekarang menjadi `IS NOT NULL`; 1.27
  membandingkan kolom dengan teks `!=`. `where(column, '>', null)`, dan
  `null` dengan perbandingan lain seperti `<` atau `>=`, sekarang melempar
  `ArgumentError`.
- `makeVisible` pada model tanpa daftar `visible:` menambahkan atribut yang
  disebut ke output, bukan hanya menampilkan atribut itu, lihat
  [Serialisasi](orm.md#serialisasi).
- Broadcast yang dibuat di dalam transaksi database menunggu commit dan
  dibuang saat rollback; `BROADCAST_AFTER_COMMIT=false` mengirim seketika,
  seperti sebelumnya, lihat [Broadcasting](broadcasting.md#origin-dan-batas).
- MySQL dan MariaDB: statement yang dihentikan karena melewati
  `DB_QUERY_TIMEOUT` (30 detik) gagal dengan `QueryException` yang
  `previous`-nya `StatementTimeoutException`, dan statement tulis yang menunggu lock baris
  juga berakhir setelah waktu itu (error 1205), bukan setelah 50 detik
  bawaan server, lihat
  [Statement timeout](database.md#statement-timeout-di-mysql-dan-mariadb).
- Counter rate limit disimpan di bawah SHA-1 key-nya
  (`RateLimiter.storeKey`), sehingga setiap batas mulai dari awal sekali
  saat upgrade, dan entri lama di tabel cache atau di Redis kedaluwarsa
  bersama window-nya. Selama rolling deploy yang versi lama dan barunya
  berbagi store `CACHE_LIMITER=database` atau `redis`, setiap versi
  menghitung di bawah key-nya sendiri, sehingga klien bisa mendapat sampai
  dua kali batasnya hingga semua server menjalankan 1.28. Kode yang membaca
  `limiter.store` dengan sebuah key memberikan `RateLimiter.storeKey(key)`.
  Proyek yang dibuat sebelum 1.28.0 mempertahankan limiter `login`-nya
  seperti semula; limiter milik starter dan template `api` sekarang
  mengubah email ke huruf kecil
  (`(await request.string('email')).toLowerCase()`). Lihat
  [Rate limiting](routing.md#rate-limiting).
- `HASH_CONCURRENCY` yang tidak di-set (atau `0`) tidak lagi berarti satu
  isolate hashing per prosesor di setiap isolate HTTP, melainkan jumlah
  yang disisakan untuk setiap isolate HTTP oleh isolate yang dijalankan
  Dart VM pada saat yang sama, paling banyak satu per prosesor dan paling
  sedikit 1: dengan flag
  VM bawaan dan empat worker `Concurrency`, 11 untuk satu isolate HTTP, 2
  untuk masing-masing dari dua, 1 untuk masing-masing dari tiga atau
  lebih. Di tempat angka itu lebih kecil dari sebelumnya, lonjakan login
  dijawab lebih lambat sementara bagian server lainnya tetap menjawab.
  `HASH_CONCURRENCY=<jumlah prosesor>` mempertahankan angka lama, dan
  bersamanya peringatan `serve` dan macet yang disebutnya; lihat
  [Isolate yang berjalan pada saat yang sama](deployment.md#isolate-yang-berjalan-pada-saat-yang-sama).

Selebihnya, termasuk perbaikan keamanan, ada di
[changelog di GitHub](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).
