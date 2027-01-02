<!-- source: teobiefy.md -->
<!-- sha256:94f63460b988 -->
# Teobiefy

`daravel_teobiefy` berbicara dengan protokol payload terenkripsi teobiefy
(v1) seperti yang diimplementasikan sebuah API Laravel, sehingga client web
dan mobile dari API tersebut bisa berkomunikasi dengan backend Daravel
tanpa perubahan satu baris pun, dan backend Laravel serta Daravel bisa
melayani client yang sama selama migrasi.

Protokolnya, seperti yang diimplementasikan aplikasi Laravel:

1. **Handshake.** Client mengirim public key X25519-nya ke
   `POST /api/v1/session-key`; server menjawab dengan public key-nya sendiri
   dan sebuah session id. Keduanya menurunkan sepasang kunci sesi
   (`crypto_kx` dari libsodium): server mendekripsi dengan `rx` apa yang
   dienkripsi client dengan `tx`-nya, dan sebaliknya.
2. **Request.** Body `{"data_enc": ..., "nonce": ...}` (ChaCha20-Poly1305
   IETF, base64) dengan header `X-Session-Id` didekripsi, lalu objek JSON-nya
   digabungkan ke input request.
3. **Response.** Field `data` dari jawaban JSON di-encode, dikompresi ke
   frame zstd, di-encode base64 (tidak dengan
   `LIBSODIUM_PAYLOAD_V2_ENABLED=true`), disegel dengan kunci `tx` sesi, lalu diganti dengan
   `data_enc` dan `nonce`.

```bash
dart pub add daravel_teobiefy
```

```dart
// bootstrap/app.dart
import 'package:daravel_teobiefy/daravel_teobiefy.dart';

Application createApp() => Application.configure(basePath: basePath)
    .withTeobiefy()
    // ...
    .create();
```

<!-- include: packages/daravel_teobiefy/test/guide_examples_test.dart#teobiefy-routes -->
```dart
// routes/api.dart
void apiRoutes(Router router) {
  router
      .post('/v1/session-key', Teobiefy.handshake)
      .middleware([Mw.throttleLimit(maxAttempts: 30)])
      .name('session-key.store');

  router.group(middleware: const ['jwt', 'teobiefy'], (r) {
    r.get('/profile', ProfileController.show);
    r.post('/evaluation-class-students/{id}', EvaluationController.update);
  });
}
```
<!-- /include -->

`Mw.throttleLimit(maxAttempts: 30)` adalah `throttle:30,1` di Laravel;
`jwt` adalah middleware autentikasi milik aplikasi sendiri.

```dotenv
LIBSODIUM_SESSION_TTL=1800            # seconds a session lives after its last use, four times that at most
LIBSODIUM_PAYLOAD_V2_ENABLED=false    # true: seal the zstd bytes, enc_v: 2
LIBSODIUM_LEGACY_KEY_ENABLED=false    # the old static key; keep it false
LIBSODIUM_LEGACY_KEY=
LIBSODIUM_STRICT_PAYLOAD=false        # true: only the decrypted payload reaches the handler
TEOBIEFY_ZSTD=compressed              # stored: zstd frames of stored blocks, as up to 1.28
```

`LIBSODIUM_STRICT_PAYLOAD=true` membuang key polos yang dikirim di samping
`data_enc` (aplikasi Laravel menggabungkannya, payload yang menang) dan
menjawab `406` untuk body polos dari client yang memegang sesi: objek yang
punya field, daftar yang ada isinya, teks, atau angka. Aktifkan
setelah semua client mengenkripsi semuanya; saat mati, perilakunya sama
dengan Laravel.

Nama-nama ini sama dengan yang dibaca aplikasi Laravel, sehingga satu `.env`
melayani keduanya.

## Sesi
<!-- sha256:aafc321f8dea -->

`Teobiefy.handshake` memvalidasi `client_public_key` (base64 dari 32 byte,
selain itu `422`), menurunkan kuncinya, lalu menyimpannya di cache dengan
session id 64-hex acak selama `LIBSODIUM_SESSION_TTL` detik setelah setiap
pemakaian, dan paling lama empat kali itu seluruhnya: dua jam menurut nilai
bawaan. Client yang masih bekerja lalu mendapat `409` untuk sesi yang
kedaluwarsa dan melakukan handshake lagi. Jawabannya berupa envelope
obiefy/api-response, sama seperti Laravel:

```json
{
  "status": 200,
  "message": "Sesi enkripsi berhasil dibuat.",
  "data": {"session_id": "…64 hex…", "server_public_key": "…", "expires_in": 1800},
  "data_count": 3
}
```

Session id bukan kredensial: session id hanya menunjuk pasangan kunci dan tidak
memberi hak apa pun. Autentikasi tetap dipegang guard di route. Handshake
memang terbuka (endpoint publik pun mengenkripsi), karena itu ada rate
limit.

Sesi disimpan di store cache default, atau di store `process` bila store
default menyimpan salinan per isolate: dengan beberapa worker, handshake
yang dijawab satu worker harus berlaku juga di worker lain. Store in-memory
menampung 10.000 entri dan membuang yang paling lama tidak dipakai di luar
itu, yaitu sesi yang menganggur lebih lama dari sebanyak itu request; Redis
tidak punya batas seperti itu.

Pemeriksaan replay menyimpan satu entri kecil per request terenkripsi selama
sesinya bisa hidup, jadi selama empat kali TTL. Di store `database`, `file`,
atau `redis`, sediakan tempat untuk request selama waktu itu. Dengan cache di
memori, entri ini punya store tersendiri di coordinator, yang ditanya semua
worker dan yang isinya tidak bisa digusur oleh apa pun yang di-cache aplikasi.
Store itu menampung 100.000. Bila penuh, yang tertua dibuang, dan **body-nya
akan diterima lagi** selama sesinya hidup; server mencatat peringatan saat itu
pertama kali terjadi. Untuk request terenkripsi lebih dari itu dalam dua jam,
pakai `CACHE_STORE=redis` atau `database`.

## Middleware
<!-- sha256:01b1b45c417b -->

Pasang `teobiefy` di route yang payload-nya dienkripsi, sesuai daftar di
aplikasi Laravel.

- Request dengan `data_enc` didekripsi dengan kunci `rx` sesi, lalu objek
  JSON-nya digabungkan ke input (`request.merge`); `data_enc` dan `nonce`
  dihapus. Body yang gagal didekripsi dijawab `406 Invalid payload`,
  begitu pula body yang dikirim ulang: setiap nonce diingat selama sesi
  hidup (protokolnya tidak punya timestamp, jadi inilah pemeriksaan replay;
  aplikasi Laravel tidak memilikinya).
- Response JSON yang punya key `data` dienkripsi dengan kunci `tx` sesi,
  kecuali `encryptResponse` membiarkannya terbuka
  ([di bawah](#jawaban-yang-terbuka)). Key lain (`status`, `message`,
  `data_count`) tetap terbuka. Response tanpa `data`, dan apa pun yang
  bukan JSON, diteruskan apa adanya. Yang disebut JSON adalah response yang
  `content-type`-nya mengatakan begitu, dengan huruf besar atau kecil. JSON
  yang sudah dikompresi handler, atau diteruskan dari server lain dalam `gzip`
  atau `deflate`, dibuka dulu; dengan `content-encoding` lain, atau dalam
  character set selain UTF-8, isinya tidak bisa dienkripsi dan jawabannya
  `500`: lakukan kompresi di luar middleware ini. Begitu juga potongan sebuah
  file JSON, yang diminta client dengan `Range`. Beberapa teks JSON dalam satu
  body (`application/x-ndjson`) di sini bukan JSON dan diteruskan terbuka.
- Tanpa sesi dan tanpa legacy key, jawabannya `409` dengan
  `type: SESSION_KEY_REQUIRED`, tidak pernah data polos; client melakukan
  handshake ulang lalu mengulang request. Body polos dari client seperti
  itu ditolak sebelum handler berjalan, dan session id yang tidak dikenal
  store (kedaluwarsa, server lain) dijawab `409` meski legacy key aktif.
- Request yang bisa mengubah sesuatu (semua method selain `GET`, `HEAD`, dan
  `OPTIONS`) dan membawa session id yang tidak dikenal store mendapat `409` itu
  sebelum handler-nya berjalan di route yang jawabannya dienkripsi, dengan atau
  tanpa body: client mengulangnya setelah handshake, dan pekerjaannya hanya
  dilakukan sekali. Lihat
  [operasi tulis dengan sesi kedaluwarsa](#operasi-tulis-dengan-sesi-kedaluwarsa)
  untuk hal-hal yang tidak bisa dikenali dengan cara ini.
- Selama store itu tidak bisa dihubungi (Redis mati), request yang membawa
  sesi, juga handshake, dijawab `503`. Sesinya masih berlaku: client
  menyimpan key-nya dan mencoba lagi nanti. Tidak ada handler yang berjalan.
  Enkripsi ulang body-nya saat mencoba lagi: store bisa saja sudah menyimpan
  nonce lama tanpa sempat menjawab, dan nonce yang dikirim ulang dijawab
  `406`. `503` juga bisa datang dari dalam handler, yang mungkin sudah menulis
  sebelumnya: ulangi operasi tulis hanya pada route dengan
  [`.idempotent()`](routing.md#percobaan-ulang-yang-aman).
- Di route seperti itu, pengulangan dibandingkan berdasarkan input sebelum
  dienkripsi, jadi client mengirim `Idempotency-Key` yang sama dan
  mengenkripsi ulang body-nya di setiap percobaan. Ini berlaku juga untuk
  `teobiefy.aes` dan profile di bawah. Jawabannya disimpan tanpa enkripsi di
  store milik route itu, lalu dienkripsi lagi untuk setiap pengulangan dengan
  key milik sesi yang bertanya: client boleh handshake lagi di antara dua
  percobaan. Tanpa `auth`, itu berarti siapa pun di alamat yang sama yang
  memegang key dan input-nya, jadi taruh route itu di balik `auth`.

`LIBSODIUM_PAYLOAD_V2_ENABLED=true` menyegel byte zstd secara langsung dan
menambahkan `enc_v: 2`; client mengenalinya dari magic number zstd setelah
dekripsi. Aktifkan hanya setelah semua client mendukungnya, sama seperti di
Laravel.

Response berupa frame zstd terkompresi, seperti yang ditulis
`zstd_compress` di sisi PHP, oleh kompresor murni Dart: tidak butuh library
native. Untuk JSON hasilnya kira-kira sekecil `zstd -3` (jawaban ujian
sintetis 308 003 byte menjadi 26 977, sedangkan `zstd -3` menulis 27 889
tanpa checksum 4 byte-nya), dan blok yang tidak mengecil disimpan apa
adanya. Semua decoder zstd bisa membacanya (sudah dicek dengan `zstd -t` dan
`zstd -d` referensi). Frame
sampai 1 MiB berupa single segment, dengan window seukuran isinya; frame
yang lebih besar menyatakan window 1 MiB, sehingga decoder yang membatasi
window-nya (`zstd -d --memory=1MB` membaca semuanya) tidak butuh lebih dari
itu.

`TEOBIEFY_ZSTD=stored` mengembalikan frame versi 1.28 dan sebelumnya: hanya
blok tersimpan (stored), sebesar JSON-nya, untuk client yang tidak bisa
membaca frame terkompresi. Semua decoder zstd membaca keduanya, jadi client
aplikasi Laravel tidak perlu diubah; nilai lain memunculkan peringatan di
`dartisan doctor` dan tetap mengompresi. Pengaturan yang sama berlaku untuk
profil `compressed` di bawah. Encoder yang diberikan aplikasi (`zstdEncoder`,
berikut ini) dipakai apa pun nilai `TEOBIEFY_ZSTD`.

### Encoder zstd
<!-- sha256:407bc892ecff -->

`zstdEncoder` mengganti fungsi yang menulis frame tersebut, sehingga aplikasi
bisa mengompresi dengan encoder-nya sendiri (misalnya libzstd lewat FFI, untuk
level lain atau kecepatan lebih) tanpa mem-fork package ini. `withTeobiefy`
dan `withTeobiefyProfiles` sama-sama menerimanya. Tanpanya keduanya memakai
penulis bawaan: `TeobiefyCrypto.zstdFrame`, atau
`TeobiefyCrypto.zstdStoredFrame` bila `TEOBIEFY_ZSTD=stored`. Dengannya,
encoder itu dipakai apa pun nilai `TEOBIEFY_ZSTD`.

<!-- include: packages/daravel_teobiefy/test/guide_examples_test.dart#teobiefy-zstd-encoder -->
```dart
// bootstrap/app.dart: Libzstd is the application's own FFI binding;
// level 3 is what the PHP side uses.
Uint8List compressPayload(Uint8List json) => Libzstd.compress(json, level: 3);

ApplicationBuilder withCompressedPayloads(ApplicationBuilder app) => app
    .withTeobiefy(zstdEncoder: compressPayload)
    .withTeobiefyProfiles(zstdEncoder: compressPayload);
```
<!-- /include -->

Encoder-nya bertipe `TeobiefyZstdEncoder`, `FutureOr<Uint8List>
Function(Uint8List data)`. Ia menerima byte yang sebaliknya akan di-frame oleh
penulis bawaan: di middleware `teobiefy` berupa JSON dari `data`
response; di profil `compressed` berupa JSON dari `data`, atau, dengan
`TEOBIEFY_REPLAY_PROTECTION` dan profil `compressed_signed` atau
`compressed_encrypted`, envelope replay (`ts`, `rnonce`, `payload`) yang
membungkusnya. Byte tersebut berupa view yang tidak bisa diubah: encoder yang
menulis ke dalamnya akan melempar exception.

Encoder harus mengembalikan satu frame Zstandard (RFC 8878) yang utuh dan bisa
dibaca decoder mana pun, tanpa dictionary dan tanpa apa pun sebelum atau
sesudahnya. Frame itu disegel, ditandatangani, atau di-base64 apa adanya,
sehingga client tidak perlu diubah; hanya empat byte pertamanya yang dicek,
terhadap magic number frame `28 B5 2F FD`.

Encoder boleh mengembalikan `Future`, misalnya untuk mengompresi body besar
dengan `Isolate.run`. Future itu harus selesai: response menunggunya dan
Daravel tidak memasang timeout, jadi encoder yang memindahkan kerjanya ke
isolate lain sebaiknya memasang timeout sendiri.

Jika encoder melempar exception, future-nya gagal, atau output-nya tidak
diawali magic number tersebut (JSON mentah, list kosong), response tersebut
di-frame oleh penulis bawaan, yaitu yang dipilih `TEOBIEFY_ZSTD` (`zstdFrame`,
atau `zstdStoredFrame` bila `stored`), sehingga library native yang rusak
tidak menjatuhkan response. Sebuah warning dicatat pada kegagalan pertama,
sekali untuk masing-masing dari dua jalur sebuah aplikasi (middleware
`teobiefy` dan profil) dan di setiap worker isolate; warning itu hanya
menyebut tipe exception, bukan pesannya, yang bisa mengutip payload. Encoder
menjadi milik aplikasi yang menerimanya: aplikasi lain, termasuk aplikasi di
sebuah test, memakai encoder-nya sendiri.

### Operasi tulis dengan sesi kedaluwarsa
<!-- sha256:0d81ecf7e796 -->

`DELETE`, atau `POST` tanpa body ("kirim ulang email"), dengan `X-Session-Id`
yang sudah kedaluwarsa ditolak sebelum handler berjalan, berdasarkan apa yang
sudah diketahui saat itu: route-nya memakai middleware `teobiefy`, dan
`encryptResponse`, bila ada, mengatakan bahwa jawabannya dienkripsi. Apa yang
akan dijawab handler belum diketahui, jadi:

- Route yang jawabannya tidak punya apa pun untuk dienkripsi (`204 No Content`,
  teks, JSON tanpa `data`) ikut ditolak, padahal jawabannya sebenarnya boleh
  lewat. Client yang mengirim session id melakukan handshake saat menerima
  `409`, jadi tidak merasakan bedanya. Agar langsung dilayani, buat
  `encryptResponse` mengembalikan false untuk route itu, atau lepaskan
  middleware-nya dengan `withoutMiddleware`. Begitu pula handshake yang tidak
  menerima body dan memasang `Teobiefy.handshakeAttribute` di handler-nya atau
  di middleware setelah `teobiefy`, bila client mengirim id lamanya ke sana.
- Sebagai global middleware, `teobiefy` berjalan sebelum route diketahui. Di
  sana operasi tulis tanpa body tetap berjalan, dan `409`-nya datang
  sesudahnya. Pasang middleware ini di route-nya.
- `encryptResponse` yang membaca sesuatu yang baru dipasang oleh handler belum
  menemukannya saat itu. Bila ia melempar exception atau mengembalikan false,
  operasi tulisnya berjalan, dan `409` tetap datang sesudahnya bila fungsi itu
  mengembalikan true pada kali kedua. Bila ia mengembalikan true, operasi
  tulisnya ditolak, meski setelah handler ia akan mengembalikan false. Lebih
  baik putuskan berdasarkan route.

Client yang tidak mengirim `X-Session-Id` mungkin tidak mengenal handshake sama
sekali, jadi operasi tulisnya yang tanpa body tetap berjalan. Jawaban tanpa
`data` sampai kepadanya; jawaban dengan `data` menjadi `409` setelah
pekerjaannya selesai, kecuali legacy key mengenkripsinya. Bila client itu
kemudian melakukan handshake dan mengulang request-nya, pekerjaannya dilakukan
dua kali: lakukan handshake sebelum operasi tulis pertama, atau pasang
[`.idempotent()`](routing.md#percobaan-ulang-yang-aman) di route-nya dan kirim
`Idempotency-Key`.

### Jawaban yang terbuka
<!-- sha256:f50647be809a -->

Aplikasi Laravel mengenkripsi jawaban route yang ada di daftar nama
route-nya; route lain menjawab terbuka, dan client-nya mengandalkan hal itu
(lebih murah, bisa di-cache, terbaca di log). `encryptResponse` memberi
middleware `teobiefy` daftar seperti itu: fungsi dari request yang
menentukan apakah jawabannya dienkripsi.

<!-- include: packages/daravel_teobiefy/test/guide_examples_test.dart#teobiefy-encrypt-response -->
```dart
// bootstrap/app.dart: these answers are encrypted, the others in clear.
ApplicationBuilder withPostEncryption(ApplicationBuilder app) =>
    app.withTeobiefy(
      encryptResponse: (request) =>
          Teobiefy.routeIs(request, const ['posts.show', 'comments.*']),
    );

// routes/api.dart
void postRoutes(Router router) {
  router.group(middleware: const ['teobiefy'], (r) {
    r.get('/posts', PostController.index).name('posts.index'); // clear
    r.get('/posts/{id}', PostController.show).name('posts.show');
    r
        .get('/posts/{id}/comments', CommentController.index)
        .name('comments.index');
  });
}
```
<!-- /include -->

`Teobiefy.routeIs(request, patterns)` adalah `$request->routeIs()` Laravel:
nama route dicocokkan dengan pola `Str::is`, `*` berarti teks apa pun,
termasuk titik, dan pola terkunci di kedua ujung, sehingga `comments.*`
cocok dengan `comments.index` tetapi tidak dengan `admin.comments.index`.
Huruf besar-kecil dibedakan, dan route tanpa nama tidak cocok dengan pola
apa pun.

Putuskan berdasarkan route, lewat namanya dengan `routeIs` atau lewat
template-nya (`request.route?.path`, misalnya `/api/posts/{id}`), jangan
berdasarkan path seperti yang dikirim client (`request.path`):
`/api/posts/7/` dan `/api/posts/%37` juga sampai ke `posts.show`, sehingga
pemeriksaan path yang tidak memperhitungkannya membiarkan jawabannya
terbuka. Jawaban yang tidak berasal dari route bernama dihitung sebagai
tanpa nama: `router.fallback` tanpa `.name(...)`, dan, bila `teobiefy`
dipasang sebagai global middleware, apa yang diteruskan `withUpstream` dari
aplikasi upstream, yang sama sekali tidak punya route. Allowlist
membiarkan jawaban seperti itu terbuka; denylist menjaganya tetap
dienkripsi.

Bila middleware dibuat sendiri, `TeobiefyMiddleware(encryptResponse: ...)`
menerima fungsi yang sama, juga sebagai global middleware
(`middleware.use([...])`): route sudah diketahui setelah handler menjawab,
tetapi belum sebelum handler berjalan
([operasi tulis dengan sesi kedaluwarsa](#operasi-tulis-dengan-sesi-kedaluwarsa)).
Dua instance dengan fungsi yang sama, atau keduanya tanpa fungsi, dihitung
satu middleware pada sebuah route, dan
`withoutMiddleware(const [TeobiefyMiddleware()])` mengecualikan alias
`teobiefy` yang didaftarkan tanpa fungsi.

- Request tetap didekripsi di setiap route di belakang `teobiefy`, apa pun
  jawaban fungsinya: body terenkripsi dibuka dengan kunci `rx` sesi dan
  diperiksa seperti di atas (`406` untuk body yang gagal dibuka atau
  dikirim ulang, `409` untuk body dari client tanpa kunci, dan body polos
  dari client seperti itu ditolak sebelum handler). Hanya jawabannya yang
  berubah.
- Pada route ini pun, sesi dari request yang mengirim `X-Session-Id` dicari,
  dan diperpanjang, sebelum handler berjalan. Jadi jawabannya `503` selama
  store sesi tidak bisa dihubungi. Client yang tetap menginginkan halaman
  seperti itu tidak perlu mengirim header-nya.
- Jawaban yang dibiarkan terbuka dikirim apa adanya dari handler, termasuk
  `data`, juga ke client tanpa sesi (request tanpa body); jawaban yang tetap
  dienkripsi tetap membutuhkan sesi (`409`).
- Tanpa `encryptResponse`, setiap jawaban JSON yang punya `data`
  dienkripsi, seperti sebelumnya.
- Fungsinya ditanyakan setelah handler menjawab, dan tidak untuk
  handshake: `Teobiefy.handshakeAttribute` tetap berarti "client belum
  punya kunci", dan jawaban handshake tetap terbuka apa pun jawaban
  fungsinya. Jangan memasang attribute itu untuk membiarkan jawaban lain
  terbuka. Untuk operasi tulis dengan session id yang tidak dikenal store,
  fungsi ini juga ditanya sebelum handler berjalan, dan true berarti langsung
  `409`.
- Bila fungsinya melempar exception, exception handler yang menjawab,
  sama seperti exception dari handler: sebuah error, bukan data terbuka.

Membiarkan jawaban terbuka adalah keputusan atas data route itu: data
keluar hanya dilindungi TLS, dan terbaca oleh apa pun yang melihat lalu
lintas HTTP setelah TLS (proxy, log, cache, developer tools browser).
Allowlist route yang dienkripsi, seperti di atas, membiarkan terbuka setiap
route yang tidak disebutnya, termasuk route baru, route yang diganti
namanya, dan route tanpa nama. Agar route seperti itu tetap dienkripsi,
daftarkan route yang menjawab terbuka:

```dart
.withTeobiefy(
  encryptResponse: (request) =>
      !Teobiefy.routeIs(request, const ['posts.index', 'comments.index']),
)
```

## Legacy key
<!-- sha256:7e4cfaa7eed3 -->

`LIBSODIUM_LEGACY_KEY_ENABLED=true` menerima kunci statis lama untuk client
tanpa sesi. Kunci itu pernah terkirim ke browser dan harus dianggap publik:
ia hanya jembatan untuk frontend lama yang masih ter-cache selama rollout,
bukan perlindungan. Saat boot muncul warning selama kunci ini aktif, dan
boot gagal bila nilainya bukan kunci base64 32 byte.

## Envelope OpenSSL (`teobiefy.aes`)
<!-- sha256:b7511de32035 -->

Sebagian API Laravel tidak memakai libsodium, melainkan override
obiefy/api-response yang mengenkripsi `data` dengan OpenSSL dan kunci statis
(`App\Helpers\OpenSslHelper`):

```php
$key = base64_decode(config('openssl.openssl_key')); // 32 bytes
$iv = random_bytes(16);
$data = json_encode($json['data']);
$json['data_enc'] = base64_encode(openssl_encrypt($data, 'aes-256-cbc', $key, OPENSSL_RAW_DATA, $iv));
$json['iv'] = base64_encode($iv);
unset($json['data']);
```

`withTeobiefyAesCbc()` menambahkan envelope itu ke aplikasi Daravel:
AES-256-CBC dengan padding PKCS#7, kunci dari `OPENSSL_KEY` (base64 dari 32
byte, dengan atau tanpa `base64:`; boot gagal bila nilainya bukan kunci),
dan IV 16 byte acak per pesan. Pasang `teobiefy.aes` di route yang
dienkripsi aplikasi Laravel (aplikasi itu memutuskannya dari nama route,
`request()->routeIs('admin.user.login')`), dan `DecryptInterceptor` di
client membuka jawabannya seperti sebelumnya:

```dart
Application.configure(basePath: basePath).withTeobiefyAesCbc() // OPENSSL_KEY

router.post('/admin/v1/user/login', AuthController.login)
    .middleware(const ['teobiefy.aes']);
```

```json
{"status": 200, "message": "ok", "data_count": 1, "data_enc": "…base64…", "iv": "…base64…"}
```

- Tanpa parameter, `data` dari response objek JSON diganti dengan `data_enc`
  dan `iv`; key lain (`status`, `message`, `data_count`, `errors`) tetap
  terbuka, sebagaimana `OpenSslHelper` membiarkannya. Response JSON tanpa
  `data`, dan apa pun yang bukan JSON, diteruskan apa adanya; status code
  dan header dipertahankan.
- `teobiefy.aes:body` mengenkripsi seluruh body JSON, apa pun isinya,
  menjadi `{"data_enc": …, "iv": …}`.
- `teobiefy.aes:decrypt` juga membuka body request yang dikirim sebagai
  `{"data_enc": …, "iv": …}` dan menggabungkan objek JSON-nya ke input (key
  polos di sampingnya tetap ada, payload yang menang; `data_enc` dan `iv`
  dihapus). Body yang tidak bisa dibuka dijawab `406 Invalid payload`. Body
  polos tetap lolos: mode ini tidak bisa membedakan client tanpa kunci dari
  client yang memilih tidak mengenkripsi. Parameter bisa digabung:
  `teobiefy.aes:body,decrypt`.
- `teobiefy.aes:php` menulis teks polos dan envelope seperti `json_encode`
  PHP (slash di dalam `data_enc` dan `iv` di-escape, karakter non-ASCII
  menjadi escape), untuk client yang membandingkan atau menandatangani byte
  yang dikirim API Laravel.
- `TeobiefyAesCbc.current.encrypt(value)` dan `.decrypt(envelope)` melakukan
  hal yang sama secara manual (misalnya payload yang dibangun di job);
  `TeobiefyAesCbc.fromKey(key)` memberi cipher di luar container.

Implementasinya dicek terhadap NIST SP 800-38A (F.2.5, CBC-AES256) dan
terhadap `openssl enc`, library yang dipanggil sisi Laravel.

**Mode ini tidak punya MAC.** Kuncinya statis dan ikut terkirim bersama
client, jadi tidak menyembunyikan apa pun dari siapa pun yang memegang
client, dan tidak ada yang mencegah ciphertext yang diubah sampai ke
handler: blok yang diubah terdekripsi menjadi sampah atau, bila penyerang
beruntung, menjadi sesuatu yang bisa di-parse. Mode ini ada agar client
dari API yang di-port tetap berjalan; ini bukan perlindungan. Pekerjaan
baru, dan client tersebut begitu bisa diperbarui, sebaiknya memakai
protokol X25519 + ChaCha20-Poly1305 di atas.

## Bersama Laravel
<!-- sha256:1af1f2957e0f -->

Test-nya mengecek pertukaran kunci dan cipher terhadap vector yang dibuat
sodium PHP (libsodium): kunci sesi `crypto_kx` dan ChaCha20-Poly1305 IETF ke
dua arah. Perbedaannya:

- Body yang gagal didekripsi dijawab `406`. Middleware Laravel memanggil
  `api()->error(406, 'Invalid payload')`, yang argumennya adalah message dan
  data, sehingga menjawab `500` dengan `message: 406`.
- Kunci sesi disimpan dengan key yang dipakai Laravel
  (`libsodium:session-key:<id>`, array berisi `rx` dan `tx` base64). Di satu
  cache Redis dengan `REDIS_SERIALIZER=php` ([Redis](redis.md)) dan prefix
  cache yang sama, kedua aplikasi bisa membaca sesi satu sama lain (belum
  dicek end to end di sini). Store `database` di core membungkus nilai dalam
  JSON, sehingga lewat store itu tidak bisa: di belakang proxy yang
  mengirim client ke keduanya, client akan menerima `409` lalu handshake
  ulang.
- Response mana yang dienkripsi ditentukan oleh letak middleware dan,
  dengan `encryptResponse`, oleh nama route yang didaftarkan aplikasi,
  seperti daftar nama route di Laravel; keyword relasi sensitif di
  Laravel tidak dibaca.

Protokol v2 di blueprint (kunci diturunkan dari bearer token, tanda tangan
request) tidak diimplementasikan: kunci yang diturunkan dari token yang
ikut dikirim di request yang sama tidak melindungi apa pun yang belum
dilindungi koneksi TLS.

## Profil payload
<!-- sha256:81d393ec5f0e -->

teobiefy-laravel-api-response 0.3 mengganti session dengan profil per route.
`withTeobiefyProfiles()` menambahkan profil dan middleware
`teobiefy.profile`:

```dart
// bootstrap/app.dart, yang berjalan sebelum `.env` dibaca: fungsinya
// dipanggil setelah itu.
.withTeobiefyProfiles(
  keysFromEnv: (env) => {'v1': env.string('TEOBIEFY_ENCRYPTION_KEY_V1')},
  responseProfiles: {'api/v1/exams/*': 'encrypted'},
  requestProfiles: {'api/v1/exams/*': 'encrypted'},
)
```

Variabel yang tidak ada menghentikan boot dengan menyebut namanya;
`env.string(name, '')` melewatkan key itu. `keys:` menerima map berisi key yang
sudah tersedia, dan keduanya boleh dipakai bersama. Dengan salah satunya,
`TEOBIEFY_ENCRYPTION_ACTIVE_KID` menyebut key yang dipakai
menulis body baru, di sini `TEOBIEFY_ENCRYPTION_ACTIVE_KID=v1`; key lainnya
tetap membaca yang pernah ditulisnya. Tanpa variabel itu response terenkripsi
menjadi 500, dan pemeriksaan konfigurasi memperingatkannya.
`signingKeysFromEnv:`, `signingKeys:`, dan
`TEOBIEFY_SIGNING_ACTIVE_KID` sama artinya untuk profil bertanda tangan. Satu
key tanpa id ditulis di `TEOBIEFY_ENCRYPTION_KEY` (`TEOBIEFY_SIGNING_KEY`),
tanpa `keys:`. Key ditulis sebagai base64 dari byte-nya, dengan atau tanpa
`base64:` di depannya, atau sebagai teks itu sendiri: 32 byte untuk enkripsi,
minimal 32 byte untuk tanda tangan. Hex tidak didekode. Teks yang juga
merupakan base64 sah dari 32 byte atau lebih dibaca sebagai base64: 64 digit
hex sebagai key tanda tangan menjadi 48 byte hasil dekodenya, bukan ke-64
karakternya. Bila pihak lain menandatangani dengan karakternya, tulis
`base64:` diikuti base64 dari karakter itu. Pemeriksaan konfigurasi menyebut
key yang panjangnya lain.

Pasang `'teobiefy.profile'` pada route atau grupnya: pola hanya berlaku di
tempat middleware itu berjalan. Pola dicocokkan dengan nama atau path route,
seperti `route_profiles` di `config/teobiefy.php`, dan dengan path sebagaimana
router membacanya, yaitu sudah di-decode dan tanpa garis miring di akhir.
`'teobiefy.profile:encrypted,plain'` pada route
menetapkan profil response dan request, seperti attribute `ResponseProfile`
dan `RequestProfile`. Profilnya adalah `plain`, `compressed`, `encrypted`,
`compressed_encrypted`, `signed`, dan `compressed_signed`.

Hanya anggota `data` dari sebuah objek JSON yang diolah menurut profil. Jawaban
tanpa `data`, misalnya map atau list biasa, dikirim apa adanya, tanpa enkripsi:
kembalikan sebuah resource, atau bungkus sebagai `{'data': …}`.

`TEOBIEFY_ENCRYPTION_DRIVER` bernilai `xchacha20-poly1305`,
`chacha20-poly1305-ietf`, atau `aes-256-gcm`; `TEOBIEFY_ENCRYPTION_KEY`,
`TEOBIEFY_ENCRYPTION_ACTIVE_KID`, `TEOBIEFY_SIGNING_KEY`,
`TEOBIEFY_SIGNING_ACTIVE_KID`, dan `TEOBIEFY_REPLAY_PROTECTION` tetap memakai
nama yang sama.

Response berupa frame Zstandard terkompresi, atau frame dengan raw block bila
`TEOBIEFY_ZSTD=stored`: semua decoder membaca keduanya. Encoder yang diberikan
ke `withTeobiefyProfiles(zstdEncoder:)` menulisnya sebagai gantinya, apa pun
nilai `TEOBIEFY_ZSTD` ([Encoder zstd](#encoder-zstd)). Request boleh memakai
frame apa pun yang ditulis `ext-zstd` atau library mobile; dictionary
ditolak. Decoder-nya murni Dart, sehingga server tidak membutuhkan library
Zstandard native.
