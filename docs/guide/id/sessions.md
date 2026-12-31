<!-- source: sessions.md -->
<!-- sha256:167fbeb81e7b -->
# Session, cookie, dan CSRF

`daravel_session` memberi route web sebuah session seperti di Laravel: id
session dibawa dalam cookie terenkripsi, atributnya disimpan di file atau di
tabel `sessions` Laravel sebagai teks PHP `serialize()` atau JSON, dan request
yang mengubah state harus membawa token CSRF. Aplikasi Laravel dan aplikasi
Daravel dengan `APP_KEY` dan penyimpanan yang sama berbagi session, cookie,
dan token seorang pengunjung.

```bash
dart pub add daravel_session
```

```dart
// bootstrap/app.dart
import 'package:daravel_session/daravel_session.dart';

Application createApp() =>
    Application.configure(basePath: basePath)
        .withSession()
        .withMigrations([...migrations, const CreateSessionsTable()])
        .withRouting(
          web: (router) {
            router.get('/cart', (request) => request.session.get('cart'));
          },
        )
        .create();
```

`withSession()` mendaftarkan tiga alias middleware dan grup `web` yang
menjalankannya dalam urutan Laravel:

| Alias | Middleware | Laravel |
| :-- | :-- | :-- |
| `encrypt_cookies` | `EncryptCookiesMiddleware` | `EncryptCookies` |
| `session` | `StartSessionMiddleware` | `StartSession` |
| `csrf` | `VerifyCsrfTokenMiddleware` | `VerifyCsrfToken` |

Route `withRouting(web:)` menjalankan grup ini, seperti `routes/web.php`
Laravel menjalankan grup `web`-nya, kecuali route itu menyebut grup ini atau
middleware-nya sendiri (lihat di bawah): session, pemeriksaan CSRF pada setiap
method kecuali `GET`, `HEAD`, dan `OPTIONS`, serta cookie terenkripsi. Route
lain (`api:`, `then:`) menyebutnya di tempat yang membutuhkan session:
`router.group(routes, middleware: ['web'])`. Route API dengan bearer token
atau JWT tidak membutuhkannya, dan tidak menanggung biayanya.
`withRouting(web: ..., webMiddleware: const [])` menjauhkan route web dari
grup ini, dan `webMiddleware: ['web', 'auth']` menjalankan daftar Anda
sendiri di sana sebagai gantinya.

Route web yang menyebut sendiri grup ini atau salah satu entrinya
(`middleware: ['web']`, atau `['encrypt_cookies', 'session', 'csrf']`) tidak
dipasang di dalamnya: seperti sebelum 1.29, setiap route menjalankan apa
yang disebutnya, dan boot mencatat notice ([Upgrade ke 1.29](upgrading.md#upgrade-ke-129)
menjelaskan apa yang dihitung menyebutnya). `csrf` membutuhkan session:
bila disebut tanpa `session` sebelumnya, route itu menjawab `500`. Dengan
`webMiddleware: ['web']` route itu dipasang, dan sejak 1.29 sebuah route
menjalankan setiap middleware sekali, di tempat ia pertama muncul: grup ini
datang lebih dulu, jadi middleware yang ditulis sebelum `'web'` di sebuah
group route web berjalan sesudah session dan pemeriksaan CSRF (kecuali
prioritas middleware mengurutkannya lain).

Route WebSocket (`router.ws`) di bawah `web:` juga menjalankan grup ini bila
route web dipasang di dalamnya:
session dibaca dan disimpan sebelum upgrade, respons `101` tidak men-set
cookie, dan apa yang dimasukkan handler socket ke session tidak disimpan.
Route WebSocket untuk client tanpa session sebaiknya ditaruh di `then:`,
atau melepas grup ini dengan `.withoutMiddleware(['web'])`.

Dengan `webMiddleware: ['web']`, sebuah request memiliki satu session,
seperti di Laravel (bila dibiarkan memutuskan sendiri, route web yang
menyebut `session` membuat route web tidak dipasang di grup ini, begitu
juga route yang menulis `const StartSessionMiddleware()` yang
didaftarkannya; route dengan `StartSessionMiddleware(...)` lain miliknya
sendiri tidak): `StartSessionMiddleware` milik route
web sendiri (disebut langsung atau
lewat alias lain) di dalam milik grup memakai session yang sudah dimulai
grup dan hanya memanggil lapisan berikutnya, sehingga opsinya sendiri,
seperti `lottery` GC-nya, tidak berlaku. `EncryptCookiesMiddleware` milik
route sendiri juga menyerahkan cookie kepada milik grup, yang `except`-nya
berlaku. `VerifyCsrfTokenMiddleware` milik route sendiri berjalan sesudah
milik grup, yang memeriksa lebih dulu: `except`-nya tidak lagi membebaskan
route itu, yang menjawab `419`. Bebaskan route itu dengan
`withSession(csrfExcept: [...])`, `.withoutMiddleware(['csrf'])` pada route
itu, atau `webMiddleware:`.

## Pengaturan
<!-- sha256:f4d2e24f9658 -->

| Variabel | Default | Fungsi |
| :-- | :-- | :-- |
| `SESSION_DRIVER` | `database` | `database` (tabel `sessions`, seperti laravel/laravel 11 sampai 13), `file` (`storage/framework/sessions`), `redis` (dengan `withRedis()`, lihat [di bawah](#driver-redis-dan-cache)), `cache` (penyimpanan cache apa pun), atau `array` (test). Versi 1.18 memakai default `file`: set `SESSION_DRIVER=file` untuk mempertahankannya |
| `SESSION_LIFETIME` | `120` | Menit session boleh menganggur |
| `SESSION_EXPIRE_ON_CLOSE` | `false` | Cookie session tanpa masa berlaku |
| `SESSION_COOKIE` | `<nama app>_session` | Nama cookie, `Str::slug(APP_NAME, '_')` seperti Laravel menurunkannya (`my_app_session`) |
| `SESSION_TABLE`, `SESSION_CONNECTION` | `sessions`, default | Tabel dan koneksi driver `database`; `SESSION_CONNECTION` juga koneksi Redis untuk driver `redis` |
| `SESSION_STORE` | `CACHE_STORE` | Penyimpanan cache untuk driver `cache`, `session.store` dari Laravel |
| `SESSION_PATH`, `SESSION_DOMAIN` | `/`, tidak ada | Cakupan cookie |
| `SESSION_SECURE_COOKIE`, `SESSION_HTTP_ONLY`, `SESSION_SAME_SITE` | `true` dengan `APP_URL` `https`, selain itu `false`; `true`; `lax` | Flag cookie; `SESSION_SAME_SITE=none` butuh flag secure, dan dengan `APP_ENV=production` `APP_URL` `https` dengan `SESSION_SECURE_COOKIE=false` mencatat peringatan saat boot (kegagalan `doctor --production`) |
| `SESSION_ENCRYPT` | `false` | Simpan payload terenkripsi dengan `Crypt`, seperti `EncryptedStore` Laravel (`Crypt::encrypt(serialize($attributes))`) |
| `SESSION_PARTITIONED_COOKIE` | `false` | `Partitioned` (CHIPS) pada cookie session dan `XSRF-TOKEN`, untuk aplikasi yang disematkan di situs lain |
| `SESSION_SERIALIZATION` | `php`, `json` dengan `COMPAT_LARAVEL_VERSION=13` | Format session baru, `session.serialization` dari Laravel |

`null` di `SESSION_SECURE_COOKIE`, `SESSION_HTTP_ONLY`, atau `SESSION_DOMAIN`
berarti tidak diisi, seperti di Laravel.

Tanpa `SESSION_SECURE_COOKIE`, cookie session, `XSRF-TOKEN`, dan remember-me
bersifat Secure bila `APP_URL` diawali `https://` (sebelum 1.31 tidak). Browser membuang cookie
Secure yang datang lewat `http` biasa, jadi situs yang dibuka lewat `http`
padahal `APP_URL`-nya `https` memulai session baru di setiap request, dan
form-nya dijawab `419`: layani situs itu lewat `https` saja, atau isi
`SESSION_SECURE_COOKIE=false`. Yang menentukan adalah skema yang dipakai
browser: di belakang proxy yang mengakhiri TLS, browser tetap memakai `https`,
dan cookie-nya berfungsi. Sebelum 1.31, `dartisan install session` menulis
`SESSION_SECURE_COOKIE=false` ke `.env`: hapus baris itu di tempat situsnya
berjalan dengan `https`.

Kedua format selalu dibaca, dan session yang tersimpan ditulis kembali dalam
format aslinya, sehingga Daravel tidak pernah me-logout pengguna dari aplikasi
Laravel yang berbagi penyimpanan yang sama. `SESSION_SERIALIZATION` menentukan
format session yang dibuat Daravel, dan Laravel harus bisa membacanya: hanya
skeleton laravel/laravel 13 yang menetapkan `'serialization' => 'json'`,
sehingga aplikasi yang di-upgrade ke 13 bisa saja masih memakai `php`.
`dartisan adopt` membaca nilainya dari `config/session.php` proyek Laravel.

Dengan beberapa isolate atau server, pakai `database` atau `redis` (atau
driver `file` di satu mesin): driver `array` hanya memori satu isolate.
`CreateSessionsTable` membuat tabel Laravel dan tidak berbuat apa-apa bila
tabelnya sudah ada. Dengan driver `database`, tabelnya dibuat di
`SESSION_CONNECTION`; tabel `migrations` tetap di koneksi default. Rollback
menghapus tabelnya hanya bila kosong, di koneksi mana pun. Bila berisi baris,
tabelnya dibiarkan, sebab baris itu bisa milik Laravel, dan keluarannya (atau
log, untuk koneksi tersendiri) menyebut perintah untuk menghapusnya. Tabel yang
kosong juga dibiarkan selama `migrations` mencatat sebuah
`..._create_users_table`, seperti di project buatan `dartisan new`
([yang ditinggalkan rollback](database.md#migrasi)).
Aplikasi yang menjalankan migrasi ini sebelum
memilih koneksi tersebut punya tabelnya di koneksi default dan migrasinya
sudah tercatat, sehingga `migrate` tidak mengerjakan apa pun: request lalu
gagal, dan log menyebut bahwa tabelnya tidak ada. Jalankan `delete from
migrations where migration = '2026_10_29_000000_create_sessions_table'` di
koneksi default, lalu `dartisan migrate`. Tabel lama tetap ada sampai Anda
menghapusnya.

Seperti di Laravel, 2 dari 100 request membersihkan sesi yang kedaluwarsa.
Pembersihan driver `database` adalah satu `DELETE` di request itu (sehingga
`refreshDatabase` ikut me-rollback-nya bersama uji). Request yang
session-nya berada di dalam `DB.transaction`, misalnya yang dibuka sebuah
middleware di sekeliling setiap route, tidak membersihkan dan
menyerahkannya kepada request lain: pembersihan yang gagal akan ikut
menggagalkan transaksi itu. Bila semua request begitu, hapus baris yang
`last_activity`-nya lebih tua dari masa hidup session lewat tugas
terjadwal. Pembersihan driver `file` justru berjalan di background, satu per satu per
isolate, dalam putaran berisi paling banyak 2.000 berkas atau 250 ms,
masing-masing melanjutkan dari posisi putaran sebelumnya, sehingga
direktori dengan banyak sesi tidak pernah menahan request lain di isolate
itu; shutdown menunggu putaran yang sedang berjalan. Kedaluwarsa
membandingkan waktu modifikasi berkas dengan `Clock.now()`, jadi `travel()`
di uji membuat berkas menua.

### Driver redis dan cache
<!-- sha256:4d1ebe07754e -->

`SESSION_DRIVER=redis` membutuhkan `daravel_redis` dan `withRedis()` di
samping `withSession()`, dengan urutan mana pun. Driver ini sama dengan driver
`redis` dari Laravel: sebuah session adalah key `REDIS_PREFIX` +
`CACHE_PREFIX` + id session, berisi payload sebagaimana `serialize()` PHP
menulis sebuah string, dan kedaluwarsa `SESSION_LIFETIME` menit setelah
request terakhir yang menyimpannya. Request yang membiarkan session seperti
semula memperpanjangnya dengan `PEXPIRE` dan tidak menulisnya lagi; untuk
pengguna Redis tanpa perintah itu, session tetap ditulis. Redis yang menghapus
session yang kedaluwarsa, jadi tidak ada garbage collection. Driver ini memakai koneksi
Redis `default`, seperti Laravel bila `SESSION_CONNECTION` tidak di-set;
`SESSION_CONNECTION=cache` memilih koneksi cache (`REDIS_CACHE_DB`), dan nama
yang bukan koneksi Redis menghentikan boot.

```dotenv
SESSION_DRIVER=redis
REDIS_PREFIX=my-app-database-   # prefix aplikasi Laravel,
CACHE_PREFIX=my-app-cache-      # agar session-nya dipakai bersama
```

Nilainya ditulis dengan `serialize()` meskipun `REDIS_SERIALIZER=json`,
agar Laravel bisa membacanya. Untuk berbagi session, beri kedua aplikasi
`APP_KEY`, `SESSION_COOKIE`, `REDIS_PREFIX`, `CACHE_PREFIX`, dan database
Redis yang sama. Set prefix secara eksplisit: default yang diturunkan dari
`APP_NAME` berbeda antarversi laravel/laravel (`<app>_cache_` atau
`<app>-cache-`), jadi salin nilainya dari `config/cache.php` dan
`config/database.php` aplikasi Laravel.

`SESSION_DRIVER=cache` menyimpan session di penyimpanan cache apa pun:
`SESSION_STORE` menyebut namanya, dan tanpa variabel itu dipakai penyimpanan
default (`CACHE_STORE`). Key-nya adalah prefix penyimpanan itu dan id
session, dan entry-nya kedaluwarsa bersama session. Di penyimpanan
`process` driver ini membaca melewati salinan dekat
`CACHE_PROCESS_L1_TTL`: logout di satu isolate langsung terlihat di isolate
lain. Sesi yang disimpan di setiap isolate (`SESSION_DRIVER=array`, atau
driver `cache` di penyimpanan `memory`) menahan `APP_ISOLATES` yang tidak
diisi pada satu isolate, dan server dengan beberapa isolate memberi
warning; dengan `APP_PROCESSES` di atas 1 server juga memberi warning untuk
driver `cache` di penyimpanan `process`, yang disimpan tiap proses
([Operasional](operations.md#app_isolatesauto)). Laravel menyediakan
handler yang sama (`CacheBasedSessionHandler`) melalui driver `apc`,
`memcached`, `dynamodb`, dan `redis`.

#### Saat penyimpanannya mati
<!-- sha256:8a1f344ef692 -->

Selama penyimpanan driver `redis` atau `cache` tidak bisa dibaca, isi sebuah
session tidak diketahui, dan session itu tidak dianggap kosong. Request yang
membaca atau mengubah session-nya (`Auth.check()`, middleware `auth`, token
CSRF di sebuah form, setiap `POST` di belakang `csrf`) dijawab
`503 Service Unavailable`. Halaman di grup `web` yang tidak pernah
menyentuhnya tetap disajikan, dan sebuah peringatan dicatat di log. Middleware
milik route ikut dihitung: `throttle` tanpa key sendiri
menanyakan siapa user-nya, agar yang
dihitung adalah user dan bukan alamatnya, jadi dengan `AUTH_GUARD=web`
halaman di belakangnya dijawab `503`, juga untuk tamu. Keduanya
tidak menulis ke penyimpanan dan tidak mengirim cookie, jadi semua orang
masih login setelah penyimpanan itu kembali. Dengan
`request.session.isUnavailable`, sebuah halaman bisa berjalan tanpanya:

```dart
router.get('/', (request) async => {
  'name': request.session.isUnavailable
      ? null
      : request.session.get<String>('name'),
});
```

Dua hal tetap berjalan:

- Pengunjung dengan cookie remember yang sah dikenali dari cookie itu, sampai
  session bisa dibaca lagi. Tidak ada yang ditulis, dan cookie-nya tetap
  seperti semula.
- Login membuat session baru dengan id baru, begitu penyimpanan menerimanya
  (bila tidak, jawabannya error, untuk `POST` sebuah `500`). Session yang lama
  tidak disentuh dan tetap berlaku sampai masa berlakunya habis; isinya, seperti
  keranjang atau user milik guard lain, tidak ikut ke session baru. Form login di
  belakang `csrf` tetap dijawab `503`.

Logout dijawab `503`, karena session-nya tidak bisa diakhiri.

Bila penyimpanannya hilang di antara pembacaan dan penyimpanan session di
akhir request, route-nya sudah berjalan. Request yang mengubah session-nya
(login, keranjang, pesan flash) lalu dijawab dengan error tanpa cookie, karena
perubahannya hilang sedangkan jawaban route mengatakan sebaliknya; apa yang
dikerjakan route di tempat lain, di database, tetap tersimpan. Begitu juga
pengunjung baru, yang session-nya belum pernah tersimpan. Error itu `503` untuk
`GET`, `HEAD`, atau `OPTIONS`, dan `500` tanpa `Retry-After` untuk method lain:
klien yang mengirim ulang pesanannya akan membuatnya tersimpan dua kali. Ini
berlaku juga untuk cache store buatan Anda sendiri, dan driver `database`
memberi status yang sama. Request yang tidak mengubah session-nya mendapat
jawabannya, dan sebuah peringatan dicatat di log. Pada penyimpanan yang tidak
menerima penulisan (replica Redis), inilah yang dialami setiap request.

Di belakang load balancer, semua ini tidak tercapai selama `/up/ready`
gagal: dengan session di Redis, server keluar dari rotasi saat Redis mati
([Redis](redis.md)). Atur `REDIS_HEALTH_CRITICAL=false` agar halaman yang
bisa berjalan tanpa session tetap disajikan.

## Session
<!-- sha256:e1f2bbda6c45 -->

```dart
final session = request.session;      // atau Session.current

session.put('cart.items', ['a']);     // key bertitik bersarang, seperti di Laravel
session.push('cart.items', 'b');
session.put('cart.items.0', 'c');    // angka adalah tempat di dalam list
session.get<String>('name', 'guest');
session.pull<int>('hits');
session.increment('views');
session.forget('name');
session.flush();

session.flash('status', 'Saved.');    // hanya untuk request berikutnya
session.now('status', 'Saving...');   // hanya untuk request ini
session.reflash();
session.keep(['status']);

session.token;                        // token CSRF
await session.regenerate();           // id baru, token baru, data sama
await session.invalidate();           // flush + id baru (logout)
session.previousUrl;                  // halaman GET terakhir
```

Atribut ditulis kembali setelah respons sebagai teks `serialize()`, dengan
key Laravel untuk entri milik framework (`_token`, `_flash.old`,
`_flash.new`, `_previous.url`), sehingga aplikasi Laravel yang membaca file
atau baris yang sama melihat apa yang akan ditulisnya sendiri. Objek PHP
yang disimpan Laravel (misalnya `ViewErrorBag`) tiba sebagai `PhpObject`,
sebuah case dari enum sebagai `PhpEnum`, dan keduanya ditulis kembali. Case
yang ada lebih dari sekali di session ditulis utuh setiap kali, sedangkan PHP
merujuk ke yang pertama: Laravel membaca hal yang sama darinya, tetapi
payload-nya lebih panjang.

`forget('cart.0')` membiarkan nomor item lain di list itu, seperti `unset`
di PHP. Satu hal berbeda dari PHP: setelah `forget` pada item terakhir,
`push` di request yang sama memakai lagi nomornya, sedangkan PHP mengambil
nomor berikutnya.

Atribut yang array dan objeknya bersarang lebih dalam dari
`phpSerializeMaxDepth` (1024) tingkat tidak dibaca maupun ditulis. Session
tersimpan sedalam itu dimulai kosong, sama seperti session yang teks
`serialize()`-nya bukan nilai yang dibaca `phpUnserialize`, dan disimpan
sebagai session baru. Atribut sedalam itu tidak
disimpan: penyimpanan melempar `ArgumentError` (respons 500), dan session
tersimpan tetap berisi apa yang sudah ada. Atribut itu sendiri sudah satu
tingkat, sehingga input request (511 tingkat JSON secara default) masih
bisa Anda bungkus dengan 512 tingkat buatan Anda. PHP sendiri membaca 4096
tingkat secara default (`unserialize_max_depth`): session yang ditulis
aplikasi Laravel dengan 1025 sampai 4096 tingkat tidak dibaca di sini.

### Session yang berakhir selagi request berjalan
<!-- sha256:3d054302d640 -->

Logout (`guard.logout()`, `session.invalidate()`) dan login mengakhiri session
dengan id lamanya. Request yang lebih lambat dan sudah memuat session itu tidak
menghidupkannya lagi: perubahannya tidak disimpan, responsnya tidak memasang
cookie session maupun `XSRF-TOKEN`, dan `request.session.isGone` bernilai true
setelah penyimpanan. Hal yang sama berlaku untuk session yang dihapus dari
store, atau yang masa berlakunya habis di Redis selagi request berjalan.
`regenerate()` di request itu juga tidak mempertahankan user-nya; login di
request itu tetap berlaku. Pada id baru, yang diperiksa hanya user milik guard
session, bukan login buatan Anda sendiri yang disimpan di session.

Jika dua request bersamaan sama-sama memberi session id baru (form yang
terkirim dua kali), biasanya keduanya tetap mempertahankan user. Untuk itu, session yang berganti id selagi ada user yang login
meninggalkan entri di tempat id lama yang menunjuk ke id baru; logout yang
mendapati session-nya sudah tidak ada juga meninggalkan entri. Entri itu tidak
bisa dipakai pengunjung sebagai session, dan di tabel `sessions` ia berupa baris
tanpa `user_id`.

Id di cookie hanya berlaku selama store mengenalnya. Untuk id lain, pengunjung
mendapat session dengan id baru.

Semua driver milik framework melakukannya dalam satu langkah: `SET ... XX` di
Redis, `UPDATE` di database, dan giliran di driver `file` serta cache store
`file`, tempat penyimpanan dan pengakhiran sebuah session berjalan bergantian di
semua isolate dan proses pada mesin itu. Untuk itu semua session berbagi satu
berkas lock (`.daravel-remove.lock` di direktori driver `file`), jadi jalankan
proses-prosesnya sebagai user yang sama; proses yang mati tidak meninggalkan
lock. Proses yang tidak bisa memakai berkas itu mencatat satu peringatan di log
dan hanya bergiliran di dalam masing-masing isolate. `SessionHandler` buatan Anda juga harus melakukannya dalam satu langkah,
dengan mengimplementasikan `ReplacingSessionHandler`: tanpa itu, session hanya
dibaca lagi sebelum ditulis. Handler yang bisa memperpanjang umur
session tanpa payload-nya mengimplementasikan `RenewingSessionHandler`, dan
itulah yang diminta darinya bila tidak ada yang berubah di dalam session.

Lakukan login, logout, dan `regenerate(destroy: true)` di luar
`DB.transaction`. Dengan driver `database`, atau driver `cache` di atas store
`database`, transaksi yang di-rollback mengembalikan session dengan id lamanya,
dan salinan cookie lama berlaku lagi. Setelah `regenerate(destroy: true)`,
pengunjung juga tetap memakai id lama itu: apa pun yang dimasukkan request ke
session setelah rollback, misalnya pesan flash, tidak disimpan, dan responsnya
tidak memasang cookie session.

### Session read-only untuk route polling
<!-- sha256:bda7872aa749 -->

Setiap request menulis kembali session-nya setelah respons, dan yang
terakhir selesai yang menang (di Redis, setiap request yang mengubah sesuatu di
dalamnya; URL sebelumnya dan penuaan data flash termasuk perubahan). Route yang melakukan polling (htmx, fallback
SSE, hitung mundur) bisa membatalkan apa yang baru dilakukan sebuah form:
poll yang memuat session sebelum suatu barang masuk ke keranjang menyimpan
keranjang tanpa barang itu, dan poll yang datang sebelum halaman berikutnya
menghabiskan pesan flash. Beri route seperti itu session read-only dengan
`session.read`:

```dart
router.get('/status', (request) => {
  'seen': request.session.get<int>('seen'),
}).middleware(['session.read']);
```

Middleware ini memuat session dan guard seperti `session`, dan tidak menulis
apa pun: tidak ada penyimpanan, penuaan flash, cookie session, `XSRF-TOKEN`
atau cookie antrean, URL sebelumnya, maupun garbage collection. Route di
dalam grup `web` cukup menyebut `session.read` (middleware session milik
grup melihatnya dan hanya membaca); route di luar grup menyebut
`session.read` sebagai ganti `session`. Route di bawah middleware session
yang berjalan sebelum routing (middleware global) juga menyebut
`session.read`. Alias ini mewakili `ReadOnlySessionMiddleware`, jadi
`.withoutMiddleware(['session.read'])` mengeluarkannya dari grup route
polling dan membiarkan session milik grup `web`; sebaliknya,
`.withoutMiddleware(['web'])` atau `.withoutMiddleware(['session'])`
membiarkan `session.read` tetap ada, dan route tetap punya session read-only
(sebut `encrypt_cookies` bersamanya, seperti route di luar grup). Cookie
remember mengenali user untuk request itu tanpa memasukkannya ke session.
Perubahan pada session read-only hanya berlaku di request itu: dalam mode
debug (`APP_DEBUG=true`) perubahan melempar `StateError`, agar route tidak
ditandai read-only karena keliru, dan selain itu perubahan pertama dicatat
sebagai peringatan. `request.session.isReadOnly` memberi tahu session mana
yang dimiliki request.

Poll tidak menjaga session tetap hidup: ia tidak memperbarui aktivitas
terakhir session maupun masa berlaku cookie, jadi user yang hanya melakukan
polling akan logout `SESSION_LIFETIME` menit setelah request biasa
terakhirnya. Logout tidak berfungsi di route read-only: di sana
`guard.logout()` tidak mengeluarkan user, jadi route logout tidak boleh
menyebut `session.read`. `guard.login(user)` dan `guard.logout()` di sana
adalah perubahan seperti yang lain: ditolak dalam mode debug, dan selain itu
hanya berlaku untuk request itu, tanpa mengubah session, cookie remember,
maupun remember token user di database. Validasi yang gagal di sana menjawab
`422`, bukan kembali dengan error yang di-flash, karena tidak ada yang
di-flash.

## Cookie
<!-- sha256:e917c68bd424 -->

`EncryptCookiesMiddleware` mengenkripsi setiap cookie yang di-set respons
dan mendekripsi cookie yang dibawa request, dengan `Crypt` dan prefix nilai
Laravel (`hmac_sha1(name . 'v2', key) . '|'`), sehingga cookie tidak bisa
dipindahkan ke nama lain dan aplikasi Laravel membaca cookie yang sama.
Cookie yang gagal didekripsi dibuang dari request. Cookie yang harus tetap
terbaca oleh script atau sistem lain ditaruh di `withSession(cookiesExcept:
['theme'])`.

## CSRF
<!-- sha256:edfcdcf85781 -->

`VerifyCsrfTokenMiddleware` meloloskan `GET`, `HEAD`, dan `OPTIONS`, dan
mewajibkan token session pada method lainnya, dari input `_token`, header
`X-CSRF-TOKEN`, atau header `X-XSRF-TOKEN`. Setiap respons men-set cookie
`XSRF-TOKEN` (terenkripsi, terbaca oleh script), yang dikirim balik Axios
dan Angular sebagai `X-XSRF-TOKEN`. Token yang hilang atau salah dijawab
`419` dengan `{"message": "CSRF token mismatch."}`, seperti Laravel.
Webhook dan endpoint lain yang dipanggil tanpa session melewati pemeriksaan
lewat `withSession(csrfExcept: ['webhooks/*'])`, atau pada route itu sendiri
lewat `.withoutMiddleware(['csrf'])`; sekumpulan endpoint seperti itu juga
bisa ditaruh di `api:` atau `then:`, di luar route web. Tanda `*` di dalam
pola berarti teks apa saja (`'shops/*/webhook'`), dan pola yang diawali
skema (`https://`, juga `http*://` dan `*://`) adalah pola untuk URL utuh
(`'https://shop.test/webhooks/*'`).

URL utuh memuat query-nya, seperti di Laravel, dan query bisa ditulis siapa
saja: `'https://shop.test/*/webhook'` juga meloloskan `POST` ke
`/account?next=/webhook` tanpa token. Letakkan `*` pada pola seperti itu di
ujungnya, di belakang path. Pola lain hanya dicocokkan dengan path; Laravel
mencarinya juga di URL utuh, sehingga di sana `'*webhook'` berakibat sama.

```html
<form method="post" action="/profile">
  <input type="hidden" name="_token" value="{{ request.session.token }}">
</form>
```

## Login
<!-- sha256:8d42f53efa97 -->

`SessionGuard` adalah session guard Laravel. Guard ini menyimpan id user pada
key `login_web_<sha1>` yang sama, sehingga user yang login di salah satu
aplikasi juga login di aplikasi lainnya. Nama session guard tidak boleh memuat
titik, karena session membacanya sebagai path: boot berhenti dengan
`ConfigException`.

```dart
.withAuth(
  (auth) => auth.session<User>('web', ModelUserProvider(User.definition)),
)
```

<!-- include: packages/daravel_session/test/guide_examples_test.dart#session-login -->
```dart
// lib/app/http/controllers/login_controller.dart
final class LoginController {
  SessionGuard<User> get guard => Auth.guard('web') as SessionGuard<User>;

  Future<Object?> store(Request request) async {
    final data = await request.validate({
      'email': Rules.required().email(),
      'password': Rules.required().string(),
    });
    // A login gives the session a new id and CSRF token (Laravel's
    // regenerate()), so an id fixed before it is worthless after it.
    final loggedIn = await guard.attempt({
      'email': data.string('email'),
      'password': data.string('password'),
    });
    if (!loggedIn) {
      throw ValidationException.withMessages({
        'email': ['These credentials do not match our records.'],
      });
    }
    return Response.redirect('/dashboard');
  }

  Future<Object?> destroy(Request request) async {
    await guard.logout();
    await request.session.invalidate();
    request.session.regenerateToken();
    return Response.redirect('/');
  }
}
```
<!-- /include -->

Lakukan logout sebelum pekerjaan yang lambat di route itu. Bila request
mencapai batas waktunya sebelum `logout()` dipanggil, client menerima `503`
dan masih login, jadi harus mencoba lagi.

`guard.login(user)` me-login-kan user yang sudah Anda pegang (misalnya
setelah registrasi), dengan id session dan token baru yang sama.

`attempt(..., remember: true)` juga menulis cookie `remember_web_<sha1>` dari
Laravel. Cookie ini butuh kolom `remember_token` yang nullable, dan me-login-kan
user di kedua aplikasi setelah session habis; `logout` menghapusnya dan
mengganti token. Login tanpa `remember` menghapus cookie itu bila cookie-nya
milik user lain, yang tidak dilakukan Laravel; cookie milik user yang sama tetap
ada.
`guard.viaRemember` memberi tahu apakah user request ini berasal dari cookie itu.

Validasi yang gagal di grup `web` mengembalikan browser atau kunjungan Inertia
ke halaman sebelumnya, dengan status 303 setelah PUT, PATCH, atau DELETE dari
Inertia. `session.errors` dan `session.old('name')` tersedia di request
berikutnya, dan password tidak pernah di-flash. Client yang mengharapkan JSON
tetap menerima 422. Form menyebut verb-nya dengan `_method`, atau lewat header
`X-HTTP-Method-Override`; `middleware.methodOverride = false` mematikannya.
Body form dibaca untuk `_method`-nya hanya bila path itu punya route `PUT`,
`PATCH`, atau `DELETE`, dalam batas body dan timeout terbesar dari route yang
mungkin dituju; route yang akhirnya dituju lalu memeriksa `bodyLimit`-nya
sendiri terhadap apa yang sudah dibaca. `_method` yang tidak dimiliki route
mana pun (`FOO`) dijawab 405, dan yang bukan kata dijawab 400, seperti di
Laravel; `GET`, `HEAD`, `OPTIONS`, `CONNECT`, dan `TRACE` diabaikan.

Pasang `Mw.auth(['web'])` (`auth:web`) setelah grup `web` pada route yang
dilindungi. Login juga menyimpan
`password_hash_web` yang dibandingkan oleh
[`auth.session`](#setelah-password-diganti).

Guest yang ditolak `auth` dikirim ke halaman login bila request tidak
mengharapkan JSON, sama seperti Laravel: ke route bernama `login`, atau ke
tempat yang disebut `withMiddleware((m) => m.redirectGuestsTo('/login'))`
(sebuah path, atau fungsi dari request yang memberikannya; `null` mempertahankan
401). Request htmx mendapat 401 dengan header `HX-Redirect`, sehingga seluruh
halaman pindah ke sana alih-alih form login ditukar ke dalam sebuah fragmen, dan
request yang mengharapkan JSON tetap mendapat 401. Session menyimpan URL untuk
kembali (`session.intendedUrl`, `url.intended` milik Laravel): halaman yang
diminta beserta query string-nya, halaman tempat htmx berada, atau untuk POST
halaman asalnya (URL situs lain tidak pernah disimpan). Setelah login,
`request.redirectIntended()` menuju ke sana:

```dart
Application.configure(basePath: '.')
    .withMiddleware((middleware) => middleware.redirectGuestsTo('/login'))
    // ...

router.post('/login', (request) async {
  final ok = await guard.attempt({
    'email': await request.input<String>('email'),
    'password': await request.input<String>('password'),
  });
  if (ok) {
    return request.redirectIntended(fallback: '/dashboard');
  }
  return Response.back(request);
});
```

Route API yang dipanggil tanpa `Accept: application/json` (skrip, `curl`) juga
di-redirect: kirim header itu, atau pertahankan 401 untuk API dengan
`redirectGuestsTo((r) => r.path.startsWith('/api') ? null : '/login')`. URL dari
origin lain tidak pernah disimpan: skema, host, dan port harus sama dengan yang
dipakai klien (di belakang proxy tepercaya, yang diteruskan,
`request.isSameOrigin(url)`), sehingga halaman `http` dari situs `https` juga
tidak disimpan. `redirectIntended` hanya mengikuti path situs ini (satu `/`,
bukan `//`) atau URL dari origin-nya, dan ke fallback bila tidak.

### Setelah password diganti
<!-- sha256:2cf9e9756c23 -->

`auth.session` (`AuthenticateSessionMiddleware`) adalah `AuthenticateSession`
milik Laravel: begitu password seorang user berganti, session-nya di perangkat
lain berakhir, apa pun driver session-nya. `dartisan install session` menyalakannya
untuk grup `web`. Di aplikasi yang sudah memakai session, nyalakan sendiri:

```dart
.withSession(authenticateSessions: true)
```

Tanpa itu, password baru tidak mengakhiri session mana pun: siapa pun yang
memegangnya tetap login sampai ia logout atau session-nya habis.
`guard.logoutOtherDevices(password)` me-logout user di semua perangkat lain tanpa
mengganti password; bila password juga diganti, panggil ini lebih dulu:

<!-- include: packages/daravel_session/test/guide_examples_test.dart#session-password -->
```dart
// lib/app/http/controllers/password_controller.dart
final class PasswordController {
  Future<Object?> update(Request request) async {
    final data = await request.validate({
      'current_password': Rules.required().currentPassword(guard: 'web'),
      'password': Rules.required().string().min(8).confirmed(),
    });
    final guard = Auth.guard('web') as SessionGuard<User>;
    // First: it ends the other sessions and remember cookies.
    await guard.logoutOtherDevices(data.string('current_password'));
    // The guard's own user, so that this session goes on.
    final user = (await guard.user())!
      ..setAttr('password', await Hash.make(data.string('password')));
    await user.save();
    return Response.back(request);
  }
}
```
<!-- /include -->

Session menyimpan HMAC dari hash password user (`password_hash_web`), dan setiap
request membandingkannya. Bila sudah tidak cocok, session dikosongkan dan
pengunjung dikirim ke halaman login seperti guest (`401` untuk JSON).

- `logoutOtherDevices` menyimpan password yang sekarang sebagai hash baru dan
  memberi user remember token baru. Cookie remember di perangkat ini ikut
  diperbarui. Password yang salah menghasilkan `ArgumentError`, jadi validasi
  dulu. Panggil di luar `DB.transaction`.
- Perangkat ini tetap login, dengan id session baru. Request-nya yang sudah
  berjalan tetap mendapat jawaban, atau `401`, dan tidak bisa menghidupkan
  session lama. Request yang dimulai sebelum jawaban dari penggantian itu tiba
  dianggap dari guest, sama seperti saat login: bila jawabannya tiba paling
  akhir, browser ini ikut logout. Begitu juga bila request yang sudah berjalan
  memberi session itu id baru sendiri (`session.regenerate()`, login dengan guard
  lain) dan jawabannya tiba paling akhir.
- Route yang hanya menyimpan password baru juga bisa, asalkan yang disimpan
  adalah user dari `guard.user()`, dan itu penyimpanan terakhir user tersebut.
  Request perangkat ini tepat pada saat itu bisa mengakhiri session.
- User yang class-nya bukan `Model` disimpan dulu dengan password baru; setelah
  itu panggil `logoutOtherDevices` dengan password baru tersebut.
- Setiap guard session yang punya user di session ikut dibandingkan. Bila
  password salah satunya berganti, seluruh session berakhir. User yang login
  lewat dua guard tetap login di keduanya.
- User tanpa password tidak dibandingkan. Jadi menghapus password (akun yang
  dikunci, atau yang mulai sekarang login lewat tempat lain) tidak mengakhiri
  session mana pun, juga tepat sesudah `logoutOtherDevices`. Simpan password acak
  sebagai gantinya, `await Hash.make(Str.random(40))`: ini mengakhiri setiap
  session yang login saat user masih punya password. Session dari login tanpa
  password (single sign-on) tetap berlanjut, jadi tolak akun yang dikunci di kode
  Anda sendiri juga.
- Session dari sebelum fitur ini dinyalakan belum punya nilai itu: nilainya
  ditambahkan dan session berlanjut. Session dengan nilai lama berakhir, jadi
  user yang mengganti password sejak login terakhirnya perlu login sekali lagi.
- Bila data user tidak bisa dibaca tepat setelah route menyimpan password baru,
  tidak ada yang tahu apakah password itu tersimpan: perangkat ini perlu login
  lagi.
- Setiap request dengan session yang login membaca user-nya, juga untuk halaman
  yang tidak menanyakannya. Selama data user tidak bisa dibaca, jawabannya `503`
  dan user tetap login.
- Bila `BCRYPT_ROUNDS` dinaikkan, login berikutnya menyimpan hash baru, dan itu
  mengakhiri session user tersebut di perangkat lain, sama seperti di Laravel.
- Sebut `auth.session` di sebuah route hanya bila ia tidak ada di grup `web`:
  route web yang menyebut middleware dari grup itu tidak dipasang di dalamnya.

Aplikasi Laravel yang memakai session yang sama membaca nilai yang sama.
Laravel 8 sampai 11, dan 12 sebelum 12.45, menyimpan hash-nya langsung: atur
`COMPAT_LARAVEL_VERSION` ke versinya, dan ke 11 untuk 12 tersebut, kalau tidak,
aplikasi yang satu me-logout user dari aplikasi yang lain. Pengaturan itu
menentukan bentuk hash yang ditulis; hash-nya dibandingkan di semua versi, begitu
juga hash di remember cookie. Nyalakan juga
`$middleware->authenticateSessions()` di sana, sebab tanpa itu session yang sudah
berakhir di sini masih berlaku di sana.

Token API terpisah: `Auth.tokenGuard().revokeAll(user)` menghapusnya, sedangkan
JWT berlaku sampai masa berlakunya habis.

## Belum tercakup
<!-- sha256:6fe7fce305f1 -->

Driver session `cookie`, `back()->withErrors()` (sebagai gantinya, panggil
`session.flashErrors(...)` sebelum redirect), dan session blocking
(`Route::block`; route polling bisa memakai
[session read-only](#session-read-only-untuk-route-polling) sebagai gantinya). Tabel
`sessions` dan format cookie Laravel adalah kontraknya; selebihnya adalah
API Daravel sendiri.

## Padanan Laravel
<!-- sha256:c9f41c6ce394 -->

Bagian lain dari Laravel yang ikut didukung, beserta API yang bisa dicari di pub.dev.

| Laravel | Daravel | API | Catatan |
| :-- | :-- | :-- | :-- |
| `Route::middleware('web')` | `withRouting(web: routes), or .group(routes, middleware: ['web'])` | `SessionApplicationBuilder` | withSession() mendaftarkan encrypt_cookies, session, dan csrf, serta grup web yang menjalankannya dengan urutan Laravel; route withRouting(web:) menjalankannya, seperti routes/web.php, kecuali route itu sendiri menyebut grup ini atau middleware-nya. |
| `SESSION_DRIVER=file\|database` | `SESSION_DRIVER=file\|database (array for tests)` | `SessionManager.extend` | Tabel sessions dan format file milik Laravel; extend() menambah driver. |
| `redirect()->guest()`, `redirect()->intended()`, `$middleware->redirectGuestsTo()` | `request.redirectIntended(fallback: '/dashboard')`, `middleware.redirectGuestsTo('/login')` | `RequestSession.redirectIntended` | Browser yang ditolak auth dikirim ke redirectGuestsTo atau route bernama login, URL-nya disimpan sebagai url.intended; JSON tetap 401, htmx mendapat HX-Redirect. |
