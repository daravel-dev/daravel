<!-- source: upgrading.md -->
<!-- sha256:6273deea9f17 -->
# Upgrade ke 1.29

Halaman ini untuk aplikasi yang berjalan di Daravel 1.28.x dan akan pindah
ke 1.29. Isinya perubahan yang paling mungkin menghentikan aplikasi seperti
itu atau mengubah perilakunya, dari yang paling berat, beserta apa yang
perlu dilakukan untuk masing-masing. Ini bukan daftar lengkap: daftar
lengkapnya ada di
[changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).
`dartisan upgrade` memindahkan paket-paketnya
([dartisan](dartisan.md#upgrade)) dan menyebut apa yang ditemukannya untuk
diperiksa sebelum deploy (batas antrean di bawah 500 ms, test yang
mengunci versi lama). Perintah itu dijalankan oleh CLI global sendiri, dan
CLI dari 1.28 tidak menyebut pemeriksaan tersebut: jalankan dulu
`dartisan self-update` (`--to=<versi>` untuk prerelease). Baca butir 1
dan 2 sebelum deploy,
karena server yang tidak memenuhinya tidak lagi bisa start. 1.29
mensyaratkan Dart 3.14 atau lebih baru, sama seperti 1.28. Aplikasi yang
masih di 1.27 mengerjakan [Upgrade ke 1.28](#upgrade-ke-128) di bawah
lebih dulu.

## Sebelum deploy
<!-- sha256:132bf1e3eaac -->

Perubahan perilaku default berikut sampai ke server produksi, atau ke
test-nya, tanpa perubahan pada kode Anda. Periksa masing-masing sebelum
deploy pertama; nomornya merujuk ke butir daftar periksa di bawah.

- `APP_KEY`: server produksi tanpa `APP_KEY` tidak lagi bisa start
  (butir 1).
- Guard JWT HS256 yang secret-nya placeholder byte nol tidak lagi bisa
  boot (butir 2).
- Load shedding aktif di produksi: worker yang event loop-nya tertinggal
  lebih dari 500 ms, atau yang query-nya menunggu koneksi database dari pool
  selama itu, menjawab `503` dengan `Retry-After: 1`. Bila
  Anda mengatur sebuah batas di `HTTP_MAX_QUEUE_DELAY`, seperti
  `.env.example` dari `dartisan new` (`200ms`), batas itu tetap berlaku dan
  sekarang juga menghitung lama menunggu koneksi. `0` atau `off` tetap
  mematikannya; nilai kosong sekarang berarti 500 ms (butir 3).
- Tiap worker membatasi jumlah handler yang berjalan sekaligus selama
  handler-handler itu mengantre untuk koneksi pool PostgreSQL atau MySQL
  yang sibuk (`HTTP_MAX_CONCURRENCY`, baru di 1.29, bernilai `auto`). Worker
  lalu menjawab lebih banyak request per detik, tetapi request yang tidak
  menjalankan query ikut menunggu di antrean yang sama, dan lama menunggu
  itu tidak terlihat di `http_request_duration_seconds` maupun
  `http_requests_in_flight`: periksa alert dan autoscaling yang memakai
  keduanya. Atur ke `0` untuk mempertahankan perilaku 1.28
  ([Yang juga perlu diketahui](#yang-juga-perlu-diketahui)).
- Group middleware `web` dan `api`, bila aplikasi mendaftarkannya,
  berjalan di setiap route `withRouting(web:)` dan `withRouting(api:)`,
  kecuali route web sudah menyebut group `web` atau middleware-nya sendiri
  (butir 4).
- `dartisan doctor --production` keluar dengan kode 1 untuk aplikasi dengan
  session dan `APP_URL` `https` yang `SESSION_SECURE_COOKIE`-nya bukan
  `true` (butir 5).
- `whereLike(..., caseSensitive: true)` sekarang membedakan huruf besar
  dan kecil di SQLite, MySQL, dan MariaDB (butir 12).
- Test yang `env`-nya mengatur `DB_CONNECTION` dan `DB_DATABASE` sekarang
  terhubung ke server itu, bukan lagi ke SQLite in-memory (butir 15).
- Server yang diminta berhenti menunggu request-nya, paling lama
  `SHUTDOWN_TIMEOUT` (30 detik): beri yang menghentikannya grace period
  lebih panjang ([Yang juga perlu diketahui](#yang-juga-perlu-diketahui)).
- `daravel_teobiefy` mengirim frame zstd terkompresi;
  `TEOBIEFY_ZSTD=stored` mengembalikan frame 1.28
  ([Yang juga perlu diketahui](#yang-juga-perlu-diketahui)).

## Daftar periksa
<!-- sha256:0dad67f14b6b -->

### 1. Server produksi wajib punya `APP_KEY`
<!-- sha256:df99e0a6517a -->

Yang terdampak: server yang berjalan dengan `APP_ENV=production`, yang juga
menjadi default bila `APP_ENV` tidak di-set, dan yang `APP_KEY`-nya kosong
atau tidak ada. Server seperti itu tidak lagi bisa start: server gagal,
sebelum mem-bind port-nya, dengan `ConfigException` yang menyebut
`APP_KEY`. Begitu juga `horizon --dashboard` dan `reverb:start` dengan
`REVERB_SERVER_AUTH=local`. Set `APP_KEY` sebelum upgrade, dengan
`dartisan key:generate` atau di environment container. Ini termasuk smoke
test, health check, dan job CI yang menjalankan build produksi
(`bin/server` dengan `APP_ENV=production` atau tanpa `APP_ENV`): beri
semuanya key untuk test. Command yang tidak melayani request tidak
terdampak.

Key yang seluruhnya byte nol (`base64:AAAA...A=`, sebuah placeholder) juga
bukan key: dengan key itu aplikasi sekarang menolak setiap signed URL,
termasuk yang dibuatnya sendiri, dan menulis peringatan saat boot. Ganti
dengan key yang sebenarnya (`dartisan key:generate --force`, karena
placeholder itu terhitung sebagai key yang sudah di-set), dan simpan key
lama di `APP_PREVIOUS_KEYS` selama `Crypt` masih harus mendekripsi apa yang
dulu dienkripsinya. Signed URL melewati key itu di sana, dan setiap boot
menulis peringatan untuk entri itu sampai Anda menghapusnya.

### 2. Secret JWT HS256: tidak boleh placeholder byte nol
<!-- sha256:05fb1e29fe2e -->

Yang terdampak: aplikasi dengan guard JWT HS256 yang secret-nya
(`JWT_SECRET`, atau `APP_KEY` bila itu tidak ada) seluruhnya byte nol, atau
tersisa kurang dari 16 byte setelah byte nol di ujungnya dibuang. Aplikasi
seperti itu tidak lagi bisa boot: pendaftaran guard melempar
`ConfigException` yang mengatakannya, dan tidak ada pengaturan untuk
mematikan pemeriksaan ini, karena siapa pun bisa menandatangani token yang
diterima guard seperti itu. Set secret yang sebenarnya: bila guard
menandatangani dengan `APP_KEY`, jalankan `dartisan key:generate --force`,
yang mengganti placeholder itu; bila dengan `JWT_SECRET`, set nilai baru
([JWT](auth.md#jwt)). Token yang ditandatangani dengan secret lama ditolak.
Ini termasuk test suite yang boot dengan placeholder byte nol sebagai
`APP_KEY` dan mendaftarkan guard JWT: beri test itu key hasil generate
(`dartisan key:generate --show` mencetaknya tanpa menulisnya).

Saat merotasi `APP_KEY` yang dipakai guard JWT untuk menandatangani,
cantumkan key lama di `JWT_PREVIOUS_SECRETS` yang baru, selain di
`APP_PREVIOUS_KEYS`: `APP_PREVIOUS_KEYS` tidak dibaca untuk JWT, jadi tanpa
itu setiap JWT yang ditandatangani sebelumnya ditolak, seperti di 1.28.
Lihat [Merotasi secret HS256](auth.md#merotasi-secret-hs256).

### 3. Load shedding aktif di produksi
<!-- sha256:43acc6274ee8 -->

Yang terdampak: server produksi yang tidak men-set `HTTP_MAX_QUEUE_DELAY`.
Server itu sekarang menjawab `503` dengan `Retry-After: 1` selama event
loop sebuah worker tertinggal lebih dari 500 ms, atau selama query-nya
terus menunggu lebih dari 500 ms untuk koneksi database dari pool; dulu
server menerima setiap request dan menjawabnya makin lama makin lambat.
Worker yang berada di bawah batas itu berperilaku seperti sebelumnya. Untuk
mempertahankan perilaku lama, set `HTTP_MAX_QUEUE_DELAY=0` (atau `off`,
atau `serve --max-queue-delay=0`); untuk memilih batas lain, set nilainya.

Aplikasi yang sudah men-set `HTTP_MAX_QUEUE_DELAY` sekarang juga menolak
request selama query-nya terus menunggu lebih lama dari nilai itu untuk
koneksi dari pool. Itu termasuk `200ms`, yang ditulis `dartisan new` ke
`.env.example` sampai rilis ini dan yang, pada lonjakan beban sebuah
benchmark, menolak request sementara nilai default tidak menolak satu pun:
set `500ms`, atau hapus barisnya untuk mendapat nilai default.
`dartisan upgrade` menyebut setiap file `.env` yang men-set kurang dari
500 ms, dan `dartisan doctor` mencatatnya di produksi.
`HTTP_MAX_QUEUE_DELAY=` (kosong) di produksi sekarang berarti default
500 ms; dulu berarti tanpa batas. `/metrics` tidak pernah ditolak selama
`METRICS_ENABLED` aktif. Lihat
[Load shedding](deployment.md#load-shedding).

### 4. Group `web` dan `api` berjalan di route file-nya
<!-- sha256:c9a08f98df5b -->

`withRouting(web:)` sekarang memutuskan apakah route web menjalankan group
middleware `web`, bila aplikasi sudah mendaftarkannya, seperti yang
dilakukan `withSession()` dari `daravel_session`. Bila `webMiddleware:`
tidak diberikan, keputusannya diambil setelah semua route terdaftar:

- Bila tidak ada route web yang menjalankan sendiri middleware dari group
  itu, setiap route web dipasang di group itu, seperti `routes/web.php` di
  Laravel. Sebuah route menjalankannya bila menyebut `'web'`, group milik
  aplikasi yang memuatnya, alias dari group itu dengan parameter yang sama
  (`'session'`; `'throttle:60,1'`, bukan `'throttle:30,1'`), atau instance
  yang dijalankan group itu atau yang sama dengannya (`const
  StartSessionMiddleware()` yang didaftarkan `withSession()`, bila ditulis
  lagi, adalah instance yang sama; `StartSessionMiddleware(lottery: ...)`
  miliknya sendiri bukan), dan tidak mengeluarkannya dengan
  `withoutMiddleware`: aturan yang sama dengan yang membuat sebuah route
  menjalankan setiap middleware sekali. Group `web` tanpa middleware
  dihitung bila sebuah route menyebutnya, langsung atau lewat group-nya.
  Route tanpa method, yang tidak pernah berjalan, tidak dihitung.
- Bila ada, aplikasi itu sudah memilih per group route apa yang dijalankan,
  seperti sebelum 1.29: tidak ada route web yang dipasang di group itu
  (satu route yang menyebutnya memutuskan untuk semua), setiap route
  menjalankan apa yang disebutnya, dan boot mencatat notice yang menyebut
  salah satu route tersebut. `webMiddleware: const []` mempertahankannya
  tanpa notice.
- `webMiddleware:` yang memutuskan sebagai gantinya: `const []` tidak
  memasang satu pun, dan `['web']` memasang setiap route web di group itu
  apa pun yang disebutnya, seperti 1.29.0-rc.1 sampai rc.3.

Route yang dipasang di group itu dan tidak menyebutnya sekarang
menjalankannya: route itu mendapat session dan cookie-nya, cookie
`XSRF-TOKEN`, enkripsi cookie (cookie yang di-set route dienkripsi, dan
cookie request yang tidak bisa didekripsi dibuang), dan pemeriksaan CSRF,
sehingga `POST`, `PUT`, `PATCH`, atau `DELETE` tanpa token session dijawab
`419`. Route yang dipanggil tanpa session, misalnya webhook di bawah
`web:`, tetap berfungsi dengan `.withoutMiddleware(['csrf'])` pada route
itu, dengan `withSession(csrfExcept: ['webhooks/*'])`, atau dengan
memindahkannya ke `api:` atau `then:`. Route WebSocket (`router.ws`) yang
dipasang di group itu juga menjalankannya; route untuk client tanpa session
tempatnya di `then:`, atau mengeluarkan group itu dengan
`.withoutMiddleware(['web'])`.

Route yang membaca session tanpa menyimpannya, misalnya poll lewat
middleware session read-only milik aplikasi, sekarang juga menjalankan
middleware session dari group itu, yang menyimpan session di akhir setiap
request, seperti `StartSession` di Laravel. Poll yang membaca session
sebelum logout lalu menyimpannya sesudahnya bisa menghidupkan lagi session
lama: bila browser menerima cookie session dari poll sesudah cookie dari
logout, pengguna bisa login lagi. Keluarkan session dari group itu pada
route `GET` seperti itu dengan `.withoutMiddleware(['session', 'csrf'])`
(cookie-nya tetap dienkripsi; bila hanya `'session'` yang dikeluarkan,
`VerifyCsrfTokenMiddleware` melempar `StateError`, bahkan pada `GET`),
atau pasang route itu di `then:` dengan middleware yang disebutnya.

Dengan `webMiddleware: ['web']`, route yang juga menyebut group itu atau
middleware-nya menjalankan masing-masing sekali:

- `VerifyCsrfTokenMiddleware(except: [...])` yang dipasang sendiri pada
  sebuah route tidak lagi mengecualikannya, karena pemeriksaan dari group
  berjalan lebih dulu: pakai salah satu cara di atas.
- `StartSessionMiddleware` atau `EncryptCookiesMiddleware` yang dipasang
  sendiri pada sebuah route berjalan di dalam yang dari group dan hanya
  memanggil lapisan berikutnya: session dan cookie berfungsi seperti
  sebelumnya, tetapi opsi dari yang di dalam (`lottery` GC-nya, `except`
  cookie-nya) tidak berlaku. Cookie yang harus tetap tidak terenkripsi
  ditulis di `withSession(cookiesExcept: [...])`.
- Group menjadi middleware terluar dari route-routenya, dan sebuah
  middleware berjalan di tempat pertama kali disebut: middleware yang
  ditulis sebelum `'web'` di
  `router.group(routes, middleware: ['x', 'web'])` berjalan setelah session
  dibaca dan CSRF diperiksa, seperti di Laravel, kecuali prioritas
  middleware mengurutkannya lain. Agar tetap pertama, tulis di
  `webMiddleware: ['x', 'web']` (di sini pun prioritas didahulukan).

Aplikasi yang mendaftarkan group `api`
(`middleware.group('api', [...])`) sekarang menjalankannya di setiap route
`withRouting(api:)`, juga di route yang tidak menyebutnya: `throttle` atau
`auth` di dalam group itu sekarang berlaku untuk setiap route api, dan
`dartisan route:list`, `dartisan openapi:generate`, serta
`dartisan client:flutter` membaca group itu pada tiap route tersebut. Route
yang tidak boleh menjalankan group itu mengeluarkannya dengan
`.withoutMiddleware(['api'])` atau pindah ke `then:`;
`withRouting(apiMiddleware: const [])` mengeluarkan setiap route api dari
group itu. Starter mendaftarkan group `api` yang kosong, jadi route-nya
menjalankan apa yang dijalankannya sebelumnya.

Pada route mana pun, middleware yang disebut dua kali (di group luar dan
sekali lagi di route, atau di dua group) dulu berjalan dua kali dan
sekarang sekali: `'throttle:60,1'` yang disebut dua kali menghitung sebuah
request satu kali terhadap batasnya.

Di test, `POST` tanpa token CSRF ke route web yang dipasang di group itu
sekarang mendapat `419`:
pakai `client.browser()` dari `daravel_test` dan `GET` sebuah halaman lebih
dulu, atau kirim `_token` atau `X-CSRF-TOKEN`
([Route web](testing.md#route-web-cookie-session-dan-csrf)). `testEnv()`
dan `bootTestApp` sekarang men-set `SESSION_DRIVER=array`. Dengan
`withSession()` dan driver session database, yang merupakan default, test
route web yang boot tanpa `testEnv()` atau `bootTestApp` dan tanpa tabel
`sessions` gagal dengan `no such table: sessions`: set
`SESSION_DRIVER=array` di environment test itu, atau jalankan migration
`CreateSessionsTable`.

### 5. `SESSION_SECURE_COOKIE` dengan `APP_URL` `https`
<!-- sha256:330b55530f64 -->

Yang terdampak: aplikasi dengan `withSession()` dan `APP_URL` `https` yang
`SESSION_SECURE_COOKIE`-nya bukan `true`; `dartisan install session`
menulis `SESSION_SECURE_COOKIE=false`. Aplikasi itu sekarang mendapat
peringatan saat boot di produksi, dan `dartisan doctor --production`, yang
dijalankan deployment sebagai gerbang, keluar dengan kode 1 karenanya. Set
`SESSION_SECURE_COOKIE=true` sebelum upgrade.

### 6. `Config.get('app')` memuat key aplikasi
<!-- sha256:e8c8d69dae39 -->

`Config.get('app.key')`, `Config.get('app.previous_keys')`,
`Config.get('app')`, dan `AppConfig.toMap()` sekarang memuat key aplikasi
apa adanya; dulu `app.key` tidak ada. Kode yang me-log, mengembalikan, atau
menserialisasi `Config.get('app')` atau `AppConfig.toMap()` sekarang
menuliskan key itu, dan `LOG_REDACT` default tidak cocok dengan `key`
maupun `previous_keys`: keluarkan key dari keluaran tersebut. Kode yang
membaca `Config.get('app.key', fallback)` dulu selalu mendapat fallback dan
sekarang mendapat key yang sebenarnya, jadi apa yang dulu dihitungnya
dengan fallback, misalnya sebuah HMAC, sekarang hasilnya berbeda.

### 7. Signed URL selama rolling deploy
<!-- sha256:7d239bb26f37 -->

`signature` dari signed URL baru berbeda dengan yang dihitung 1.28 untuk
URL yang sama. URL yang ditandatangani 1.28 tetap terverifikasi di 1.29,
tetapi server yang masih di 1.28, selama rolling deploy atau setelah
rollback, menjawab `403` untuk URL yang ditandatangani 1.29: set
`SIGNED_URL_DECODED_KEY=true` sampai setiap server menjalankan 1.29, lalu
hapus. Test yang membandingkan signed URL dengan string tetap perlu nilai
barunya.

URL yang ditandatangani dengan key yang sekarang tercantum di
`APP_PREVIOUS_KEYS` terverifikasi lagi; dulu dijawab `403`. Untuk mencabut
semua signed URL yang beredar dengan merotasi `APP_KEY`, jangan cantumkan
key lama di `APP_PREVIOUS_KEYS`, yang juga membuat `Crypt` berhenti
mendekripsi dengan key itu. Lihat [Signed URL](routing.md#signed-url).

### 8. Request dengan dua cara framing dijawab `400`
<!-- sha256:d7abca9e99fa -->

Client yang mengirim `Transfer-Encoding: chunked` bersama `Content-Length`,
atau menyebut `chunked` dua kali, sekarang mendapat `400` dan koneksinya
ditutup; dulu request-nya dilayani. Request dengan satu cara framing
dilayani seperti sebelumnya.

### 9. MySQL dan MariaDB
<!-- sha256:d69bd49c9e78 -->

`daravel_mysql` tidak lagi bergantung pada `mysql_dart`: client wire
protocol-nya, mysql_dart 4.0.1, disertakan (vendored) di dalam paket,
sehingga dipelihara dan dirilis bersama Daravel. Penyertaan itu tidak
mengubah apa yang dikerjakan client tersebut. Yang bisa terlihat oleh
aplikasi darinya:

- `previous` dari `QueryException` sekarang adalah `MySQLException`,
  `MySQLServerException`, `MySQLClientException`, atau
  `MySQLProtocolException` dari `package:daravel_mysql`. Pemeriksaan
  seperti `e.previous is MySQLServerException` dengan class yang di-import
  dari `package:mysql_dart/exception.dart` tidak lagi cocok: import
  class itu dari `package:daravel_mysql/daravel_mysql.dart`. File yang
  meng-import kedua library dan menyebut salah satu dari empat class itu
  mendapat error ambiguous import sampai salah satunya disembunyikan.
- Aplikasi yang meng-import `mysql_dart` secara langsung harus
  mencantumkannya di `pubspec.yaml` sendiri: paket itu tidak lagi ikut
  bersama `daravel_mysql`.
- Callback `MySqlDriver(onConnectionOpen:)` yang parameternya bertipe
  `MySQLConnection` dari mysql_dart tidak lagi bisa dikompilasi: hapus
  tipenya.

Dua perubahan lain di database ini:

- `DB_STATEMENT_CACHE_SIZE` yang di-set dan bukan bilangan bulat minimal 1
  sekarang menghentikan boot (koneksi default) atau menggagalkan
  koneksinya; dulu diabaikan
  ([Prepared statement](database.md#prepared-statement-di-mysql-dan-mariadb)).
- Dengan statement timeout di mode `server`, yang merupakan default, dan
  `DB_QUERY_TIMEOUT` 1,5 detik atau lebih (default-nya 30 detik), menunggu
  row lock sekarang gagal setengah detik atau lebih sebelum timeout, dengan
  error 1205, yang dicoba lagi oleh `transaction(attempts:)`
  ([Statement timeout](database.md#statement-timeout-di-mysql-dan-mariadb)).

### 10. Tanggal yang dibaca dari teks
<!-- sha256:73e75f414011 -->

Ada dua perubahan. Yang pertama untuk server yang zona waktunya (`TZ`, atau
zona sistem bila `TZ` tidak di-set) bukan UTC; yang kedua berlaku di setiap
zona.

Teks tanpa zona yang dibaca `parseDateTime` dan cast tanggal tidak lagi
bergantung pada zona mesin: di zona yang punya daylight saving time, waktu
jam dinding pada jam yang dilompati sekarang terbaca seperti tertulis,
dalam UTC, sedangkan dulu terbaca satu jam lebih lambat, dan
`DatabaseNotification.createdAt` serta `readAt` membaca teks ISO-8601 tanpa
zona sebagai UTC, bukan dalam zona mesin. Untuk kolom yang menyimpan jam
dinding zona lain, 1.29 punya `Cast.dateTimeIn` dan `Cast.dateIn`, lihat
[Berbagi database dengan aplikasi Laravel yang tidak di UTC](database.md#berbagi-database-dengan-aplikasi-laravel-yang-tidak-di-utc).

`toJson` tidak lagi memanggil `getAttr` yang di-override untuk kolom
`Cast.dateTime` atau `Cast.date` yang nilainya diberikan driver sebagai
teks tanggal SQL (selalu di MySQL dan MariaDB, di SQLite bila disimpan
begitu), seperti `attributesToArray` di Laravel tidak memanggil
`getAttribute`. Model yang mengubah tanggal seperti itu di `getAttr`
mendeklarasikan accessor untuk kolom tersebut.

### 11. SQLite: migration yang membangun ulang tabel yang dirujuk
<!-- sha256:6b30b27c983c -->

Di SQLite, pembangunan ulang tabel di dalam transaksi (setiap migration
berjalan di dalam transaksi secara default) sekarang gagal dengan
`StateError` dan tidak mengubah apa pun bila tabel lain merujuk tabel yang
dibangun ulang itu dengan `ON DELETE CASCADE`, `SET NULL`, atau
`SET DEFAULT` dan punya baris yang berisi key; dulu baris-baris itu
terhapus atau dikosongkan. Override `bool get withinTransaction => false`
di migration seperti itu. Test `refreshDatabase` (`db.test`) juga berjalan
di dalam transaksi: test yang membangun ulang tabel induk seperti itu
selagi tabel anaknya punya baris sekarang mendapat `StateError`; hapus
baris anaknya lebih dulu, atau tulis test itu dengan `test` dan
`migrateFresh()`.

### 12. `whereLike` dan huruf di luar ASCII
<!-- sha256:5b914bbb8db5 -->

- Di SQLite, `whereLike(column, pattern)` default, yang case-insensitive,
  sekarang menulis `column LIKE ?`, seperti `SQLiteGrammar` di Laravel.
  Huruf besar-kecil tetap diabaikan untuk `A` sampai `Z`, tetapi
  `whereLike('name', 'Élan')` sekarang menemukan `Élan` dan tidak lagi
  `élan`.
- Di PostgreSQL sekarang ditulis `LOWER(column) LIKE LOWER(?)`, sehingga
  barisnya mengikuti cara database mengubah huruf menjadi huruf kecil; di
  database dengan locale libc yang `LC_CTYPE`-nya `C` atau `POSIX`, huruf
  kapital di luar ASCII tidak lagi cocok dengan huruf kecilnya.
- `whereLike(column, pattern, caseSensitive: true)` sekarang membedakan
  huruf besar-kecil di SQLite, MySQL, dan MariaDB; dulu tidak: query yang
  mengandalkan `alice` cocok untuk `Alice` mengembalikan lebih sedikit
  baris.

### 13. Upload: CSV menjadi `text/csv`
<!-- sha256:5396e093ffe5 -->

Upload teks yang merupakan CSV menurut uji libmagic (kebanyakan file
berpemisah koma dengan tiga kolom dan baris atau lebih) sekarang `text/csv`
dan `csv` untuk `UploadedFile.mimeType`; dulu `text/plain` dan `txt`:
`mimes:txt` tanpa `csv`, dan `mimetypes:text/plain` tanpa `text/csv`,
sekarang menolaknya, dan `hashName()`, `store()`, serta `extension` memberi
`.csv` untuk file itu. `mimes:csv,txt` menerimanya dalam kedua keadaan.
Teks 8-bit (Windows-1252, ISO-8859-1) dan teks UTF-16 dengan byte order
mark sekarang terbaca sebagai `text/plain`; dulu
`application/octet-stream` ([Upload file](validation.md#upload-file)).

### 14. `daravel_medialibrary`: konversi bergiliran
<!-- sha256:00a750b5af34 -->

- Bila 64 giliran sudah menunggu di satu isolate, upload yang konversinya
  harus dibuat saat file ditambahkan membuat `toMediaCollection` melempar
  `ConversionQueueFullException` sebelum apa pun darinya disimpan; request
  menjawabnya `503`, dan client bisa mengirim upload itu lagi. Di 1.28
  semuanya menunggu. `MEDIA_CONVERSION_MAX_QUEUE=none` mengembalikan
  perilaku itu.
- `MEDIA_MAX_CONCURRENT_CONVERSIONS` sekarang menghitung media yang
  konversinya berjalan bersamaan, masing-masing men-decode gambarnya satu
  kali untuk semua konversinya; dulu yang dihitung adalah konversi.
- Saat sebuah file ditambahkan, `registerMediaConversions` juga dipanggil
  dengan media yang belum disimpan, `id`-nya null, untuk memeriksa antrean
  konversi sebelum apa pun disimpan: kode di sana yang membaca `id` harus
  memperhitungkan hal itu.
- File media yang merupakan CSV menurut uji di butir 13 disimpan dengan
  `mime_type` `text/csv`: `acceptsMimeTypes(['text/plain'])` sekarang
  menolaknya, jadi cantumkan `text/csv` juga.
- `Disk` buatan sendiri sekarang menerima `putStream` untuk `addMedia`,
  `addMediaFromPath`, dan `addMediaFromDisk` dari disk lain, dan `copy`
  untuk `addMediaFromDisk` di disk media itu sendiri; dulu menerima `put`
  dengan seluruh isi file. Disk sumber `addMediaFromDisk` menerima `size`
  dan `readStream`; dulu menerima `getBytes`.
- Dengan `daravel_s3`, file media sekarang punya `Content-Type` yang dibaca
  dari isinya; dulu dari ekstensinya. Objek yang disimpan sebelumnya tetap
  dengan tipenya.

Lihat [Konversi](medialibrary.md#konversi).

### 15. Test memilih database lewat `DB_CONNECTION`
<!-- sha256:d3ab64a105aa -->

Test yang `env`-nya (pada `bootTestApp` atau `testEnv`) men-set
`DB_CONNECTION` ke `mysql`, `mariadb`, atau `pgsql` bersama `DB_DATABASE`
sekarang tersambung ke server itu; dulu test berjalan di SQLite in-memory:
arahkan ke database test, atau tambahkan `'DB_URL': 'sqlite::memory:'` agar
tetap di SQLite seperti di 1.28. Tanpa `DB_DATABASE`, database-nya tetap
`:memory:`, dan membuka koneksi itu melempar `ConfigException` sebelum ada
koneksi yang dibuat; begitu juga test yang memakai koneksi bawaan bernama
`pgsql`, `mysql`, atau `mariadb` lewat namanya, yang dulu berjalan di
SQLite in-memory. Test yang hanya men-set `DB_DATABASE` sekarang memakai
file SQLite itu. `testEnv()` sekarang berisi
`DB_DATABASE=:memory:` dan `DB_URL` kosong, bukan lagi
`DB_URL=sqlite::memory:`, jadi test yang membandingkan `testEnv()` dengan
sebuah map melihat nilai baru. Di luar test pun, koneksi PostgreSQL, MySQL,
atau MariaDB yang dikonfigurasi dengan database `:memory:` sekarang
melempar `ConfigException` saat dibuka.

### 16. Nama publik baru bisa bentrok dengan nama Anda
<!-- sha256:dc0568d0ac8e -->

1.29 menambah nama publik ke `package:daravel` dan paket lainnya. Di antara
nama top-level-nya ada `MaintenanceModeDriver`, `FileBasedMaintenanceMode`,
`CacheBasedMaintenanceMode`, `DiskWriteOptions`, `WriteOptionsDisk`,
`TemporaryUrlDisk`, `TemporaryUploadDisk`, `PresignedRequest`,
`PresignedPost`, `TraceContext`, `ColumnGeneration`,
`ColumnGenerationType`, `DatabaseBatchRepository`, dan
`AttemptReclaimableQueueDriver`, serta di `package:daravel_medialibrary`
`InvalidUrl`, `MimeTypeNotAllowed`, `UnreachableUrl`,
`ConversionQueueFullException`, `PresignedMediaUpload`, dan
`InvalidUploadToken`. File yang meng-import class Anda dengan salah satu
nama itu, dan meng-import paketnya tanpa prefix, tidak lagi bisa
dikompilasi di tempat nama itu dipakai (`ambiguous_import`): sembunyikan
nama dari paket di file itu atau ganti nama class Anda. Selain itu:

- `QueryBuilder` dan `ModelQuery` punya banyak method `or…` baru,
  `whereNested`, `whereNotLike`, dan `orWhereNotLike`, `QueryBuilder` juga
  `paginateJson`, dan `ModelQuery` juga `whereNot`, `whereNotBetween`,
  `whereExists`, `whereNotExists`,
  `whereJsonContains`, `whereJsonLength`, `whereAll`, `whereNone`, dan
  `havingRaw`: extension aplikasi pada salah satu tipe itu yang
  mendeklarasikan member dengan salah satu nama tersebut sekarang tertutup
  oleh method dari class-nya.
- Model dengan `InteractsWithMedia` yang mendeklarasikan instance member
  bernama `addMediaFromUrl`, `addMediaFromStream`, `addMediaFromBase64`,
  atau `addMediaFromPresignedUpload` dengan signature lain tidak lagi bisa
  dikompilasi.
- `Cast` adalah sealed class dengan dua subtipe baru, `ZonedDateTimeCast`
  dan `ZonedDateCast`: `switch` yang menyebut setiap subtipe `Cast` tanpa
  default case tidak lagi bisa dikompilasi sampai menangani keduanya.
- Class yang `implements Migration` sekarang juga harus
  mengimplementasikan `withinTransaction`
  (`bool get withinTransaction => true` mempertahankan transaksinya).

Changelog mencantumkan setiap nama baru di bawah "Upgrading can change what
an application sees" ([Versioning](releases.md#versioning)).

## Yang juga perlu diketahui
<!-- sha256:990e73032ca2 -->

- `dartisan down` dan `up` sekarang mem-boot aplikasi, jadi aplikasi yang
  tidak bisa boot tidak lagi bisa diturunkan atau dinaikkan dengan
  keduanya: hapus `storage/framework/down` secara manual dalam keadaan itu.
  `APP_MAINTENANCE_DRIVER` selain `file`, `cache`, atau kosong, yang dulu
  diabaikan, sekarang menghentikan boot, dan payload `down` yang entri
  `except`-nya tanpa garis miring di depan, dengan garis miring di
  belakang, atau memuat `*` sekarang membiarkan lebih banyak path terbuka
  daripada sebelumnya
  ([Mode maintenance](deployment.md#mode-maintenance)).
- `daravel_permission`: `PERMISSION_GUARD` yang kosong
  (`PERMISSION_GUARD=`) dulu membuat nama guard kosong; sekarang nilainya
  `web`, sama seperti bila tidak di-set. Role dan permission yang dibuat
  dengan guard kosong itu tidak lagi terjangkau: pindahkan dengan
  `UPDATE roles SET guard_name = 'web' WHERE guard_name = ''` dan hal yang
  sama pada `permissions`, lalu `dartisan permission:cache-reset`.
- Server produksi yang menyimpan cache, rate limit, atau lock unique job di
  store `memory`, `array`, `process`, atau `file`, termasuk nilai
  default-nya, menulis satu peringatan saat start, kecuali
  `APP_CLUSTERED=false` di-set. Server tetap start.
- Membaca key konfigurasi yang tidak didefinisikan section mana pun menulis
  peringatan satu kali per key di tiap isolate.
- Job yang terpotong saat Horizon berhenti sekarang langsung kembali, tidak
  lagi setelah `QUEUE_RETRY_AFTER`. Bila tidak ada percobaan tersisa
  (`tries` bernilai 1 secara default), worker berikutnya mencatatnya di
  `failed_jobs` dengan `MaxAttemptsExceededException` tanpa menjalankannya.
- String command terjadwal yang memuat opsi
  (`schedule.command('queue:prune-batches --hours=48')`) sekarang
  menjalankan command itu dengan opsinya; dulu seluruh string dianggap nama
  command dan task itu gagal setiap kali dijalankan.
- Rule tanggal membaca tanggal relatif: `after:today`, `before:tomorrow`,
  dan `after:+1 week` sekarang dibandingkan dengan tanggal saat ini; dulu
  setiap nilai gagal, jadi rule yang mengandalkan kegagalan itu sekarang
  meloloskan nilai. Field bernama `today`, `tomorrow`, atau yang mirip
  tanggal relatif lain tidak lagi dibaca oleh rule tanggal yang
  menyebutnya.
- Request dengan header `traceparent` yang valid punya `trace_id`,
  `span_id`, dan `parent_span_id` di log context-nya, di samping
  `request_id`: pipeline log melihat tiga key tambahan pada baris-baris
  itu.
- Response `daravel_teobiefy` membawa frame zstd terkompresi; dulu frame
  tersimpan (stored). Setiap decoder zstd membaca keduanya, jadi client
  tidak perlu diubah; `TEOBIEFY_ZSTD=stored` mengembalikan frame 1.28.
- Query yang group bersarangnya kosong dulu gagal dengan syntax error SQL
  dan sekarang berjalan tanpa kondisi itu: pencarian database
  `daravel_scout` pada model yang `toSearchableArray()`-nya tidak menyebut
  kolom, dan `Filter.multiLike([])` dari `daravel_teorion`, sekarang
  mengembalikan setiap baris yang diizinkan bagian query lainnya.
- Dengan `COMPAT_LARAVEL_VERSION` 8 sampai 11, body `simplePaginate()`
  tidak lagi memuat `current_page_url`, dan dengan nilai 8 body
  `cursorPaginate()` tidak lagi memuat `next_cursor` dan `prev_cursor`.
  Nilai default, 12, menulis key yang sama seperti sebelumnya.
- `daravel_excel`: file compound OLE2 (workbook `.xls`, workbook yang
  dilindungi password) yang diberikan ke `Excel.import` atau
  `Excel.toArray` sekarang melempar
  `UnsupportedSpreadsheetFormatException`; dulu melempar error lain atau,
  bila bernama `.csv`, terbaca sebagai baris-baris acak.
- Request htmx untuk halaman dashboard (Pulse, Horizon, Reverb, log viewer)
  mendapat `204` dengan `HX-Redirect`, bukan halamannya.
- `dartisan test:stress` mengukur redirect, tidak mengikutinya, dan
  `dartisan new` yang dijalankan dari source checkout tanpa `--path-deps`,
  `--path`, atau `--source` keluar dengan kode 1, tidak membuat proyek.
- Server yang diminta berhenti sekarang menunggu request yang sedang
  berjalan, paling lama `SHUTDOWN_TIMEOUT` (30 detik secara default); dulu
  server berakhir 250 ms setelah sinyal, apa pun yang sedang ditangani.
  Jaga agar grace period dari yang menghentikan server lebih panjang dari
  timeout itu, atau turunkan timeout-nya: `docker stop` dan Docker Compose
  menunggu 10 detik, Kubernetes 30 detik. Embedded worker
  (`serve --embed-queue`, `--embed-scheduler`, `--embed-worker`) berhenti
  dalam waktu yang sama, selagi request diselesaikan
  ([Graceful shutdown](operations.md#graceful-shutdown)).
- Dengan lebih dari satu isolate, `HTTP_MAX_HEADER_BYTES`,
  `HTTP_MAX_HEADER_LINE_BYTES`, dan `HTTP_MAX_HEADERS` sekarang diterapkan;
  dulu worker memakai batas default, apa pun isi ketiganya. Server yang
  memasang batas lebih ketat mulai menjawab `431` untuk request yang
  melewatinya.
- `HTTP_MAX_CONCURRENCY` (`serve --max-concurrency`) adalah pengaturan baru,
  dan bernilai `auto` bila tidak diatur: selama handler sebuah worker
  mengantre untuk koneksi pool PostgreSQL atau MySQL yang sibuk, worker
  menjalankan kira-kira sebanyak yang bisa dilayani pool itu dan request
  lain menunggu giliran sesuai urutan datangnya. Pada bacaan Chirper dengan
  400 koneksi, satu worker menjawab 2 008 sampai 2 015 request per detik,
  dan 1 305 tanpanya. Kerugiannya: request yang tidak menjalankan query ikut
  menunggu di antrean itu (206 ms di tengah beban tersebut, 2,5 ms
  tanpanya), dan ekspor dengan ratusan query mendapat bagian pool yang lebih
  besar daripada bacaan di sampingnya. Metrik: lama menunggu giliran tidak
  masuk ke `http_request_duration_seconds` dan request yang mengantre tidak
  terhitung di `http_requests_in_flight`, jadi tambahkan
  `http_requests_waiting` ke dashboard, alert, dan autoscaling yang
  memakainya; `HTTP_REQUEST_TIMEOUT` mulai dihitung sesudah menunggu.
  Handler di server yang menunggu layanan lain, tidak memakai database, atau
  memakai SQLite berjalan seperti sebelumnya. Atur ke `0` atau `off` untuk mematikannya, atau ke sebuah
  angka untuk menetapkan batasnya; `HTTP_MAX_QUEUE_DELAY` lalu ikut
  menghitung lama menunggu giliran
  ([Konkurensi handler](deployment.md#konkurensi-handler)).

## Upgrade ke 1.28
<!-- sha256:4a61c10f62da -->

Bagian ini untuk aplikasi yang berjalan di Daravel 1.27.x, baik yang
berhenti di 1.28 maupun yang lanjut ke 1.29. Isinya perubahan di 1.28 yang
paling mungkin menghentikan aplikasi seperti itu atau mengubah perilakunya,
dari yang paling berat, beserta apa yang perlu dilakukan untuk
masing-masing. Baca butir 1 dan 2 bagian ini sebelum menjalankan
`dartisan upgrade`, karena keduanya perlu ditangani lebih dulu.

### 1. Dart 3.14 atau lebih baru
<!-- sha256:260d60bcf44b -->

Setiap paket 1.28 mensyaratkan Dart SDK `^3.14.0`, yang dibawa Flutter 3.50
atau lebih baru; 1.27 mensyaratkan `^3.13.0`. Pada SDK yang lebih lama,
`dart pub get` untuk `pubspec.yaml` yang meminta 1.28 gagal: version solving
berhenti dengan pesan yang menyebut versi SDK yang disyaratkan paket.
Upgrade SDK lebih dulu, beserta semua tempat yang mengunci versinya:
`.fvmrc`, tag image `dart:<versi>` di `Dockerfile`, dan `sdk:` pada job CI.
`environment: sdk` di `pubspec.yaml` aplikasi sendiri boleh tetap seperti
semula.

### 2. MySQL dan MariaDB: koneksi memakai UTC
<!-- sha256:362e4d79bc05 -->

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
<!-- sha256:a7495a232b74 -->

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
<!-- sha256:22c44accf77c -->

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
<!-- sha256:9b9fe284aac0 -->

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
<!-- sha256:4785586d07f2 -->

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
<!-- sha256:b5668eeb705e -->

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
<!-- sha256:96029bc5853d -->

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
<!-- sha256:ac075c2d727d -->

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

### Yang juga perlu diketahui untuk 1.28
<!-- sha256:48b491f54e3e -->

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
