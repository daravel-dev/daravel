<!-- source: auth.md -->
<!-- sha256:cc3a353f4185 -->
# Autentikasi dan otorisasi

Guard didaftarkan di `bootstrap/app.dart`:

<!-- include: packages/daravel/test/docs/security_examples_test.dart#auth-guards -->
```dart
.withAuth((auth) {
  auth.token<User>('token', ModelUserProvider(User.definition));
  auth.jwt<User>('jwt', ModelUserProvider(User.definition));
})
```
<!-- /include -->

Model memakai mixin `AuthenticatableModel`. `Auth.user()`, `Auth.id()`,
`Auth.check()`, dan `Auth.guard('jwt')` bekerja di mana saja di dalam
request, job, atau command; middleware `auth` (atau `auth:jwt`) menjawab 401
dengan `{"message": "Unauthenticated."}`. Request yang tidak mengharapkan
JSON (browser) dikirim ke halaman login bila ada: route bernama `login`,
atau `middleware.redirectGuestsTo('/login')`, sama seperti Laravel (lihat
[Session](sessions.md)).

## Personal access token (Sanctum)
<!-- sha256:2392c630ab84 -->

<!-- include: packages/daravel/test/docs/security_examples_test.dart#auth-token -->
```dart
// lib/app/http/controllers/token_controller.dart
final class TokenController {
  Future<Object?> store(Request request) async {
    final data = await request.validate({
      'email': Rules.required().email(),
      'password': Rules.required().string(),
    });
    final user = await Auth.retrieveByCredentials<User>({
      'email': data.string('email'),
      'password': data.string('password'),
    });
    if (user == null) {
      throw ValidationException.withMessages({
        'email': ['Invalid credentials.'],
      });
    }
    final token = await Auth.issueToken(user, 'cli', abilities: ['posts:read']);
    return {'token': token.plainTextToken, 'token_type': 'Bearer'};
  }
}
```
<!-- /include -->

`Auth.retrieveByCredentials` mencari user lalu memeriksa password
terhadap hash yang tersimpan, dan menjawab `null` bila salah satunya gagal;
method provider Laravel dengan nama itu hanya mencari user.

Pasang limiter di setiap route yang memeriksa password atau kode: proyek dari
`dartisan new` punya `Mw.throttle('login')`, 5 percobaan per menit untuk satu
alamat email dan satu klien. Akhiri dengan `.failsClosed()` seperti di proyek
baru: selama store limit-nya mati, login lalu ditolak. Tanpa itu,
[setiap server menghitung sendiri](routing.md#rate-limiting) selama store
mati.

Token memakai format dan tabel Sanctum 4: client menerima
`{id}|{40 karakter acak}{checksum crc32b}`, baris di `personal_access_tokens`
menyimpan SHA-256 dari semua bagian setelah `|`, dan `tokenable_type` adalah
kelas Laravel milik model (`App\Models\User`). Token yang dibuat Laravel bisa
dipakai login di Daravel, begitu juga sebaliknya. `SANCTUM_TOKEN_PREFIX`
menambahkan `token_prefix` Sanctum; `AUTH_TOKEN_EXPIRATION` (menit)
menetapkan masa berlaku global. Tanpa variabel itu, token yang
`expires_at`-nya `NULL` (atau `infinity` di PostgreSQL) tidak pernah
kedaluwarsa; token yang
`expires_at`-nya bukan tanggal dianggap kedaluwarsa. `tokenCan`,
`revokeCurrent`, `revokeAll`, dan `pruneExpired` tersedia di
`Auth.tokenGuard()`. Perintah `sanctum:prune-expired` tidak ada: panggil
`Auth.tokenGuard().pruneExpired(olderThan: const Duration(hours: 24))` dari
jadwal, dengan `olderThan` sebagai pengganti `--hours`. Tanpa itu, semua token
yang kedaluwarsa dihapus. Seperti pada perintah itu, token yang melewati masa
berlaku global milik guard dianggap kedaluwarsa, apa pun isi `expires_at`-nya;
untuk itu hanya token user milik guard tersebut yang diperiksa. Bila beberapa
guard berbagi user dan tabel yang sama, panggil dari guard dengan masa berlaku
terpanjang.

`tokenable_id` adalah kolom bilangan bulat, seperti di migrasi Sanctum. Bila key
user Anda berupa teks (UUID, ULID, `0007`), ubah dulu kolom itu menjadi teks
lewat migrasi: `table.string('tokenable_id', length: 36).change()`. Sebelum itu,
`Auth.issueToken` melempar `ArgumentError` untuk key yang akan dianggap kolom
tersebut sebagai key lain.

Setiap guard menyimpan token yang dipakainya untuk mengautentikasi request,
dan hanya menjawab dari token yang diautentikasinya sendiri.
`Auth.tokenGuard('api').currentAccessToken()`, `tokenCan`, dan
`revokeCurrent` membaca token yang dipakai guard `api` untuk
mengautentikasi, sedangkan `Auth.jwtGuard('jwt').claims()` dan `invalidate()`
membaca claim dari JWT yang diverifikasi guard `jwt`. Saat ditanya pada
sebuah request, guard mengautentikasi apa yang dibawa request untuknya, guard
mana pun yang mengautentikasi request tersebut: guard yang tidak menerima
credential apa pun dari request menjawab seperti untuk guest
(`currentAccessToken()` dan `claims()` bernilai `null`, `tokenCan` bernilai
`false`, serta `revokeCurrent` dan `invalidate()` tidak mencabut apa pun),
dan setiap guard yang menerima credential menyimpan tokennya sendiri. Sanctum
menyimpan token pada user (`$user->currentAccessToken()`); di sini guard yang
ditanya.

Tanpa nama, `Auth.tokenGuard()` dan `Auth.jwtGuard()` adalah guard aktif
request (guard yang dipakai middleware `auth` untuk mengautentikasi, atau
guard default bila tidak ada) bila jenisnya sesuai, dan selain itu guard
pertama yang didaftarkan dari jenis tersebut. Pada route yang diautentikasi
guard dari jenis lain (misalnya di balik `auth:web`), guard pertama itu
menjawab dari bearer token apa pun yang dibawa request untuknya, jadi
sebutkan nama guard saat memeriksa ability:
`Auth.tokenGuard('api').tokenCan('posts:read')`.

Guard didaftarkan dengan namanya sendiri, sekali saja: `register` menolak
dengan `ConfigException` guard yang `name`-nya berbeda dari nama
pendaftarannya, atau sama dengan nama guard yang sudah terdaftar. Guard
buatan Anda sendiri menyimpan tokennya dengan
`AuthScope.state().setToken(name, token)` dan membacanya dengan
`tokenOf(name)`.

`{id}` pada token adalah key tabel: integer, seperti yang dibuat migration
Sanctum. Bila sisi Laravel memberi model `PersonalAccessToken` trait
`HasUuids` atau `HasUlids`, daftarkan guard dengan key yang sama, sehingga
token baru mendapat UUID atau ULID dan hanya id seperti itu yang dicari:
`auth.token<User>('token', provider, keyType: KeyType.uuid)`. Token yang
id-nya tidak mungkin menjadi key tabel ditolak sebelum database ditanya.

Login yang gagal lewat `ModelUserProvider` memakan satu pemeriksaan password,
apa pun isi nilai tersimpan maupun credential-nya: terhadap hash tersimpan
akun bila pemeriksaan bisa berjalan terhadap hash itu, dan selain itu
terhadap hash dummy dengan driver dan cost yang dikonfigurasi; jawabannya
`false`. Biaya sebuah pemeriksaan mengikuti hash yang diperiksa, sehingga
akun yang hash tersimpannya memakai parameter lain daripada yang
dikonfigurasi dijawab dalam waktu yang berbeda sampai login yang berhasil
meng-hash ulang password-nya. Hash tersimpan yang ditolak `HASH_VERIFY` juga
dijawab `false`, dan aplikasi mencatat warning yang menyebut kedua driver,
paling banyak satu per menit.

Dengan provider buatan Anda, login yang tidak menemukan akun menjalankan
pemeriksaan password hanya bila dikirimi credential berupa string yang
namanya mengandung `password`: provider yang tidak melakukan hashing (kode
sekali pakai, API key) dan tidak dikirimi credential seperti itu tidak
memakan pemeriksaan password. Provider yang melakukan hashing bisa menjawab
`validateCredentials` lewat `HashManager.checkLogin`; biaya login yang gagal
lalu sama bila provider itu memakai `HashManager` dari container, tempat
login yang tidak menemukan akun diperiksa.

`ModelUserProvider` mencari akun dengan semua credential kecuali yang
namanya mengandung `password`, yaitu aturan Laravel, dan kecuali yang
dinamai `passwordKey`, yang dikeluarkan Daravel sebagai tambahan:
`passwordKey` tidak pernah menjadi kolom pencarian.

Database bisa menemukan sebuah teks lewat teks lain yang tidak sama persis:
collation yang lazim di MySQL dan MariaDB mengabaikan huruf besar-kecil, aksen,
dan spasi di akhir. Provider menemukan akunnya lewat ejaan seperti itu, dan
[rate limit menghitung semuanya sebagai satu](routing.md#rate-limiting). Nomor
pegawai di kolom angka ditemukan juga dengan nol yang tercetak di kartunya
(`000123`), dan tanggal atau waktu dalam bentuk yang diawali tahunnya, termasuk
yang ditulis `DateTime.toIso8601String`. Lewat teks lain yang dianggap database
sama dengan yang tersimpan, akunnya tidak ada, misalnya UUID tanpa tanda
hubungnya: ubah dulu ke bentuk yang tersimpan sebelum bertanya. Provider buatan
sendiri yang bertanya ke database seperti itu bisa berbuat sama:
`RateLimiter.storeKey(ditanya) == RateLimiter.storeKey(tersimpan)` menjawab
apakah dua teks dihitung sebagai satu.

## JWT
<!-- sha256:701c3fa316bd -->

`Auth.issueJwt(user)` menandatangani token HS256 dengan `JWT_SECRET` (atau
`APP_KEY`), atau [EdDSA](#eddsa) atau [ES256](#es256) dengan `JWT_PUBLIC_KEY` /
`JWT_PRIVATE_KEY`.
Verifikasi menolak `alg: none`, algoritma tanpa kunci yang dikonfigurasi,
tanda tangan yang salah, dan token kedaluwarsa. Token juga harus memuat
klaim di `JWT_REQUIRED_CLAIMS` (dipisah koma, `exp` secara bawaan, seperti
`required_claims` di tymon/jwt-auth; kosongkan agar tidak ada yang
diwajibkan): token tanpa klaim itu ditolak seperti token tidak sah lainnya,
sehingga token tanpa `exp` tidak lagi berlaku selamanya. `exp`, `nbf`, atau
`iat` yang bukan NumericDate terbatas dalam rentang `DateTime`, termasuk
`null`, selalu ditolak, begitu juga token dengan header `crit`, karena Daravel
tidak mengenal ekstensi kritis apa pun (RFC 7515 §4.1.11). Token hanya dibaca
persis seperti penulisan di RFC: base64url tanpa padding, `alg` dengan huruf
besar-kecil sesuai nama terdaftarnya (`HS256`, bukan `hs256`), dan, bila
`JWT_AUDIENCE` diisi, `aud` berupa teks atau daftar teks. Guard menulis `exp`, `iat`, `sub`,
dan `jti` ke token buatannya sendiri, serta `nbf` dan `iss` bila keduanya
diwajibkan; saat boot muncul peringatan untuk klaim wajib yang tidak ditulis
guard. Token dari penerbit lain yang tidak membawa `jti` juga bisa dicabut:
id-nya lalu `sha256:` dan 43 karakter, dibuat dari bagian yang ditandatangani,
dan id itulah yang diterima `JwtDenylist` buatan sendiri.
`Auth.jwtGuard().invalidate()` mencabut token sampai kedaluwarsa (ditambah
leeway): denylist disimpan di cache store default, sehingga dengan
`CACHE_STORE=database` (atau Redis) semua mesin menolak token itu. Bila
cache store-nya `process` atau yang disimpan di setiap isolate (`memory`, atau
buatan sendiri yang scope-nya isolate), id yang dicabut
mendapat store tersendiri di coordinator, sehingga semua worker isolate
menolak token itu dan key yang di-cache aplikasi tidak dapat
menggusurnya. Store itu menyimpan `JWT_DENYLIST_MAX_ENTRIES` id (100.000).
Bila penuh, id yang kedaluwarsa dihapus, paling sering sekali untuk setiap
seperenam belas dari jumlah itu id baru; bila itu tidak memberi tempat, atau
baru saja dilakukan, yang dibuang adalah id yang pencabutan atau pemakaian
terakhirnya paling lama. Bila token itu belum kedaluwarsa, **token itu diterima
lagi** sampai kedaluwarsa, dan server mencatat peringatan
saat itu pertama kali terjadi. Tentukan ukurannya
dari masa berlaku token dikali jumlah logout per detik, atau pakai
`CACHE_STORE=database` atau `redis`, yang tidak punya batas seperti itu. Id token tanpa `exp`, yang hanya lolos bila
`JWT_REQUIRED_CLAIMS` tidak memuat `exp`, disimpan selamanya, jadi id
semacam itu terus bertambah. Store `database` menyimpan id paling lama sampai
18 Januari 2038, mendekati batas kolom `expiration` 32-bit. Id dengan panjang dan
karakter apa pun diterima, juga dari token yang ditandatangani penerbit lain:
satu pencabutan adalah dua baris di tabel `cache`, satu di bawah hash id-nya,
dan satu di bawah id itu sendiri untuk server rilis sebelumnya selama
deployment. PostgreSQL, MySQL, dan MariaDB tidak bisa memuat baris kedua untuk
id yang bersama prefix-nya (`CACHE_PREFIX` dan `jwt_denylist:`) lebih dari 255
karakter: pencabutan seperti itu berlaku di semua server setelah tidak ada lagi
server rilis sebelumnya.

> **`dartisan cache:clear` dan `Cache.flush()` juga menghapus id yang sudah
> dicabut** bila `CACHE_STORE` adalah `file`, `database`, `redis`, atau
> `tiered`. Setelah itu token yang sudah dicabut berlaku lagi sampai
> kedaluwarsa, dan token tanpa `exp` berlaku lagi untuk seterusnya. Bila itu
> tidak boleh terjadi, ganti sekaligus kunci penanda tangannya dan jangan
> cantumkan kunci lama di `JWT_PREVIOUS_SECRETS`; semua token lalu berakhir.
> `JWT_TTL` yang pendek membuat jangka waktu itu singkat.

Selama store itu tidak bisa dibaca (Redis atau database mati), request yang
membawa token yang sah dijawab `503 Service Unavailable` di tempat user-nya
ditanyakan: di balik `auth`, oleh `request.user()`, feature flag, atau sesi
MCP, atau oleh limit `throttle` tanpa kunci sendiri, yang menghitung per
user. Tidak diketahui
apakah token itu sudah dicabut, jadi token tidak diterima, dan jawabannya
bukan `401`, yang membuat client membuang token yang masih sah. Request tanpa
token dan route yang tidak pernah menanyakan user tetap berjalan. Logout
(`Auth.jwtGuard().invalidate()`) yang tidak diterima store juga dijawab
`503`: token-nya masih berlaku, jadi client menyimpannya dan logout lagi
nanti.

Dengan `CACHE_STORE=file`, pencabutan sudah tersimpan di disk sebelum
`invalidate()` selesai, sehingga listrik yang padam tepat setelah logout
tidak membatalkannya (kecuali disk mengonfirmasi data yang belum
ditulisnya). Id yang dicabut tetap dianggap dicabut walaupun filenya rusak,
atau `value`-nya di tabel `cache` pada `CACHE_STORE=database`: hanya logout
yang menulisnya, jadi token-nya dijawab `401`. File yang tidak bisa dibaca
(karena izinnya) dijawab `503`, seperti di atas. Menghapus file itu, atau
menjalankan `dartisan cache:clear`, berarti melupakan pencabutannya: lakukan
hanya bila token-nya sudah kedaluwarsa.

Panggil `invalidate()` sebelum pekerjaan yang lambat di route logout. Bila
request mencapai batas waktunya sebelum pemanggilan itu, client menerima `503`
dan token-nya masih berlaku, jadi harus mencoba lagi.

Di Linux, token EdDSA ditandatangani dan diverifikasi oleh `libcrypto` sistem
(OpenSSL 3, `libcrypto.so.3`): token yang sama byte demi byte, sekitar dua
puluh kali lebih cepat daripada implementasi Dart (sekitar 0,05 ms untuk
menandatangani token dan 0,1 ms untuk memverifikasinya, bukan 2 ms). Jika library itu tidak ada (image container slim mungkin tidak
menyertakannya), di sistem lain, atau dengan `DARAVEL_NATIVE_CRYPT=false`
di environment proses (tidak dibaca dari `.env`), implementasi Dart yang menandatangani dan memverifikasi.

### Register, login, dan logout dengan JWT
<!-- sha256:5c0c334c1ea6 -->

Proyek baru login dengan personal access token. Untuk memakai JWT sebagai
gantinya, daftarkan guard-nya dan jadikan guard default, sehingga `Mw.auth()`
dan `Auth.user()` memakainya (`shouldUse` mengalahkan `AUTH_GUARD` di `.env`):

<!-- include: packages/daravel/test/docs/security_examples_test.dart#auth-jwt-guard -->
```dart
.withAuth((auth) {
  auth
    ..jwt<User>('jwt', ModelUserProvider(User.definition))
    ..shouldUse('jwt'); // the guard of Mw.auth() and Auth.user()
})
```
<!-- /include -->

<!-- include: packages/daravel/test/docs/security_examples_test.dart#auth-jwt-controller -->
```dart
// lib/app/http/controllers/auth_controller.dart
final class AuthController {
  Future<Object?> register(Request request) async {
    final data = await request.validate({
      'name': Rules.required().string().max(255),
      'email': Rules.required().email().unique('users'),
      'password': Rules.required().string().min(8).confirmed(),
    });
    final user = await User.create({
      'name': data.string('name'),
      'email': data.string('email'),
      'password': await Hash.make(data.string('password')),
    });
    return Response.created(await _token(user));
  }

  Future<Object?> login(Request request) async {
    final data = await request.validate({
      'email': Rules.required().email(),
      'password': Rules.required().string(),
    });
    final user = await Auth.retrieveByCredentials<User>({
      'email': data.string('email'),
      'password': data.string('password'),
    });
    if (user == null) {
      throw ValidationException.withMessages({
        'email': ['These credentials do not match our records.'],
      });
    }
    return _token(user);
  }

  Future<Object?> logout(Request request) async {
    await Auth.jwtGuard().invalidate(); // the token of this request
    return Response.noContent();
  }

  Future<Map<String, Object?>> _token(User user) async => {
    'token': await Auth.issueJwt(user),
    'token_type': 'Bearer',
  };
}
```
<!-- /include -->

<!-- include: packages/daravel/test/docs/security_examples_test.dart#auth-jwt-routes -->
```dart
// routes/api.dart
void apiRoutes(Router router) {
  final auth = AuthController();

  router.post('/auth/register', auth.register).middleware([
    Mw.throttle('register'),
  ]);
  router.post('/auth/login', auth.login).middleware([Mw.throttle('login')]);
  router.post('/auth/logout', auth.logout).middleware([Mw.auth()]);
}
```
<!-- /include -->

`Mw.throttle('login')` adalah limiter `login` dari `withRateLimits`: di proyek
dari `dartisan new`, 5 percobaan per menit untuk satu alamat email dan satu
klien. Pasang limiter di setiap route yang memeriksa password atau kode. Saat
store penyimpan batas tidak tersedia, limiter itu menolak semua login
(`failsClosed()`); tanpa itu, [setiap server menghitung
sendiri](routing.md#rate-limiting).

Di proyek dari `dartisan new`, controller dan route-nya sudah ada: ganti
`Auth.issueToken(user, 'api')` dengan `Auth.issueJwt(user)` dan pakai
hasilnya langsung sebagai token (berupa string, tanpa `.plainTextToken`),
lalu ganti `Auth.tokenGuard().revokeCurrent()` dengan
`Auth.jwtGuard().invalidate()`. Hapus juga tugas `tokens:prune` dari
`routes/console.dart`: tugas itu menghapus personal access token yang
kedaluwarsa dan gagal bila tidak ada guard token yang terdaftar. Setelah itu
satu test dari template tidak berlaku lagi: hapus `tokens are Sanctum tokens`
di `test/conformance/api_contract_test.dart`, karena JWT bukan token Sanctum.
`test/feature/auth_test.dart` tetap seperti adanya.

### ES256
<!-- sha256:11d18c2cf07e -->

`JWT_ALGO=ES256` menandatangani dengan ECDSA P-256 dan SHA-256, seperti
tymon/jwt-auth dan firebase/php-jwt, sehingga token berlaku dua arah antara
aplikasi Laravel dan Daravel yang berbagi pasangan kunci. Kuncinya PEM,
seperti yang ditulis `openssl` dan dibaca tymon, atau `file://` diikuti
path-nya:

```bash
openssl ecparam -name prime256v1 -genkey -noout -out jwt-private.pem
openssl ec -in jwt-private.pem -pubout -out jwt-public.pem
```

```dotenv
JWT_ALGO=ES256
JWT_PRIVATE_KEY=file:///etc/app/jwt-private.pem   # untuk menandatangani; SEC 1 atau PKCS#8
JWT_PUBLIC_KEY=file:///etc/app/jwt-public.pem     # diturunkan dari kunci privat bila tidak diisi
```

Kunci yang disimpan dalam satu baris `.env` boleh menulis pindah barisnya
sebagai `\n`. Kunci terenkripsi tidak dibaca (`JWT_PASSPHRASE` tidak ada
padanannya), begitu juga kurva selain P-256. Layanan yang hanya
memverifikasi cukup mengisi `JWT_PUBLIC_KEY`. Di kode,
`Es256JwtKey.fromPem(privateKey:, publicKey:)` dan
`Es256JwtKey.fromJwk({...})` (JWK dengan `crv` `P-256`, seperti yang
dicantumkan JWKS) membuat kunci untuk `JwtCodec`.

Tanda tangannya 64 byte `r || s` sesuai RFC 7518. Di Linux, `libcrypto`
sistem yang menandatangani dan memverifikasi, sekitar tiga puluh kali lebih
cepat daripada implementasi Dart (`pointycastle`): sekitar 0,15 ms, bukan
6 ms, untuk memverifikasi token, begitu pula dengan kunci yang dibaca dari
PEM, yang kunci publiknya diturunkan OpenSSL. Di tempat lain, atau dengan
`DARAVEL_NATIVE_CRYPT=false` di environment, implementasi Dart yang bekerja. Verifikasi
memberi jawaban yang sama di kedua cara: untuk sedikit tanda tangan tidak
sah yang dilaporkan OpenSSL sebagai error alih-alih penolakan (5 dari 262
vektor Wycheproof), implementasi Dart yang menjawab. Tanda tangan ECDSA tidak
deterministik: `libcrypto` memakai nonce acak, implementasi Dart nonce
RFC 6979, sehingga menandatangani klaim yang sama dua kali menghasilkan dua
token yang sama-sama sah. Bandingkan klaimnya, jangan tokennya.

### EdDSA
<!-- sha256:ac7b3d4abf57 -->

`JWT_ALGO=EdDSA` menandatangani dengan Ed25519. Kuncinya bukan PEM, melainkan
base64 dari 32 byte setiap kunci:

```bash
openssl genpkey -algorithm ed25519 -out jwt.pem
openssl pkey -in jwt.pem -outform DER | tail -c 32 | base64           # JWT_PRIVATE_KEY
openssl pkey -in jwt.pem -pubout -outform DER | tail -c 32 | base64   # JWT_PUBLIC_KEY
```

### Berbagi token dengan tymon/jwt-auth
<!-- sha256:14be7be9e2ff -->

Aplikasi Laravel yang memakai tymon/jwt-auth (guard `jwt` dengan
`lock_subject`) dapat berbagi token dengan Daravel bila keduanya memakai
secret yang sama dan setelan berikut:

```dotenv
JWT_SECRET=<JWT_SECRET dari Laravel>
JWT_SUBJECT_CLASS=App\Models\User   # prv = sha1 dari nama class ini, seperti yang ditulis tymon
JWT_ISSUER_CLAIM=https://api.example.com   # iss untuk token yang diterbitkan (default APP_URL); wajib bagi tymon, tidak diperiksa
JWT_TTL=23040                       # menit, sama dengan ttl tymon
JWT_LEEWAY=0                        # detik, sama dengan leeway tymon
```

Token yang diterbitkan Laravel lalu dapat dipakai untuk login sebagai user
yang sama di Daravel, dan sebaliknya; `prv` untuk class model lain ditolak.

### Merotasi secret HS256
<!-- sha256:474190c35139 -->

Token baru ditandatangani dengan secret yang sedang dipakai (`JWT_SECRET`,
atau `APP_KEY` bila tidak ada). Secret dari sebelum rotasi memverifikasi
token yang dulu ditandatanganinya, dan tidak pernah menandatangani,
setelah dicantumkan di `JWT_PREVIOUS_SECRETS` (dipisah koma), mana pun
dari keduanya yang dipakai guard untuk menandatangani:

```dotenv
JWT_SECRET=<secret yang baru>
JWT_PREVIOUS_SECRETS=<secret yang lama>
```

`APP_PREVIOUS_KEYS` tidak dibaca: `APP_KEY` lama yang disimpan di sana
agar `Crypt` tetap bisa mendekripsi, mungkin kunci yang dirotasi karena
bocor, tidak memverifikasi JWT apa pun. Untuk merotasi `APP_KEY` yang
dipakai guard JWT untuk menandatangani, dan menjaga user-nya tetap login,
buat kunci baru, taruh kunci lama di `APP_PREVIOUS_KEYS` untuk `Crypt` dan
signed URL, dan juga di `JWT_PREVIOUS_SECRETS`:

```dotenv
APP_KEY=<kunci yang baru>
APP_PREVIOUS_KEYS=<kunci yang lama>
JWT_PREVIOUS_SECRETS=<kunci yang lama>   # apa adanya, termasuk base64:
```

Secret lama ditulis seperti secret-nya sendiri, berupa teks atau
`base64:` diikuti byte-nya, sehingga `APP_KEY` lama yang dicantumkan apa
adanya menghasilkan byte yang dulu dipakai guard untuk menandatangani.
Spasi di sekitar sebuah entri diabaikan, dan secret yang memuat koma
dicantumkan dalam bentuk `base64:`. Guard yang pindah dari `APP_KEY` ke
`JWT_SECRET` miliknya sendiri mencantumkan `APP_KEY` itu dengan cara yang
sama. Setelah token yang ditandatangani secret lama sudah kedaluwarsa
(`JWT_TTL`), hapus secret itu: sejak saat itu token yang
ditandatanganinya ditolak. Daftar ini hanya dibaca untuk HS256,
tidak dengan `JWT_ALGO=EdDSA` atau `ES256`.

Secret lama memverifikasi token apa pun `kid` di header-nya, sehingga
`JWT_KID` boleh tetap, berganti, muncul, atau hilang saat rotasi: token
yang ditandatangani sebelumnya tetap lolos, dan token baru membawa
`JWT_KID` yang berlaku sekarang. `kid` hanya memilih kunci yang dipakai
untuk memeriksa token dan tidak membuktikan apa pun, karena token tanpa
`kid` diperiksa dengan semua kunci.

HMAC mengisi kunci dengan byte nol sampai ukuran blok-nya, sehingga kunci
yang seluruhnya byte nol, seperti placeholder `base64:AAAA...A=`, sama
dengan kunci kosong, yang bisa dipakai siapa saja untuk menandatangani.
Secret yang sedang dipakai harus minimal 32 byte dan masih menyisakan
minimal 16 byte setelah byte nol di ujungnya dibuang; bila tidak, boot
berhenti dengan `ConfigException`. Secret lama yang tidak akan lolos
sebagai secret yang sedang dipakai (lebih pendek, sebagian besar byte nol,
base64 yang rusak setelah `base64:`) dilewati, dan boot mencatat
peringatan yang menyebut posisinya di daftar, tidak pernah nilainya; entri
kosong dilewati tanpa peringatan.

Codec buatan sendiri menangani `kid` dengan cara yang sama:
`JwtCodec(keys: [current], previousKeys: [old])` menandatangani dengan
`current` dan memverifikasi dengan keduanya. Kunci lama tanpa `kid`
dicoba apa pun `kid` sebuah token; kunci lama dengan `kid` dicoba untuk
token ber-`kid` itu dan token tanpa `kid`. Aturan panjang di atas milik
guard: codec seperti itu hanya mendapat penolakan dari `HmacJwtKey`, yang
melempar error untuk secret yang kosong atau seluruhnya byte nol.

### Token dari identity provider (RS256, JWKS)
<!-- sha256:83a628bece4e -->

Google, Firebase Authentication, Auth0, Okta, Keycloak dan sejenisnya
menandatangani token dengan RS256 dan menerbitkan kunci publiknya sebagai
JSON Web Key Set. `JwksVerifier` memeriksa token dengan kunci tersebut:

<!-- include: packages/daravel/test/docs/security_examples_test.dart#auth-jwks -->
```dart
// ID tokens of Firebase Authentication (Google, email, ...).
final firebase = JwksVerifier.firebase('my-project');

// ID tokens of Google Sign-In, for one OAuth client.
final google = JwksVerifier.google('123.apps.googleusercontent.com');

// Any other provider: here the access tokens Auth0 issues for an API.
final auth0 = JwksVerifier(
  Uri.parse('https://tenant.eu.auth0.com/.well-known/jwks.json'),
  issuers: {'https://tenant.eu.auth0.com/'},
  audience: 'https://api.example.com',
  algorithms: {JwtAlgorithm.rs256},
);

Future<String?> firebaseUid(String idToken) async {
  try {
    return (await firebase.verify(idToken)).subject;
  } on JwtKeysUnavailableException {
    abort(503); // Google's keys could not be loaded: not the token's fault
  } on JwtException {
    return null; // refused
  }
}
```
<!-- /include -->

**Token milik siapa.** `issuers` dan `audience` wajib diisi. Provider
menandatangani token semua pelanggannya dengan kunci yang sama, jadi token
yang diterbitkan untuk aplikasi orang lain pun bertanda tangan sah, dan hanya
`aud` yang membedakannya. `algorithms` mempersempit RS256, ES256 dan EdDSA
yang diterima secara default; kedua preset hanya menerima RS256. `validate:`
adalah tempat memeriksa klaim lainnya: boleh asinkron, dan melempar
`JwtException` untuk menolak.

`aud` yang berupa daftar diterima bila `audience` Anda ada di dalamnya (kedua
preset menolak daftar). Token seperti itu juga ditujukan untuk pihak lain, dan
`azp`, bila provider menulisnya, menyebut client yang menerima token itu.
`verify` tidak memeriksa `azp`, karena client lain di sana bisa saja benar:
saat aplikasi mobile login dengan Google, `aud` berisi client id server Anda
dan `azp` client id aplikasinya. Bila hanya client tertentu yang boleh
memanggil Anda, bandingkan `azp` di `validate:` dengan id semua client itu.

**Jenis tokennya.** ID token memberi tahu aplikasi siapa yang login, dan
`aud`-nya adalah OAuth client. Access token membuka sebuah API, dan `aud`-nya
adalah API itu. Jangan menerima yang satu sebagai yang lain: `verify`
memeriksa siapa yang menandatangani token dan untuk siapa, bukan jenisnya.
Bila keduanya bisa membawa audience yang sama, periksa penanda yang
didokumentasikan provider, misalnya header `typ` (`at+jwt`) di
`claims.header` atau sebuah klaim. Access token Amazon Cognito, contohnya,
hanya membawa `aud` bila sebuah resource diminta: beri `audience: null`, lalu
periksa `token_use` (`access`), `client_id` dan scope-nya di `validate:`.

**User yang mana.** `sub` hanya unik di dalam issuer-nya: simpan keduanya
bersama bila Anda menerima beberapa issuer. Bila ada tenant, kunci proyek
menandatangani token semua tenant, jadi periksa juga tenant-nya
(`firebase.tenant` di token Firebase). Google menandatangani token service
account dengan kunci dan issuer yang sama dengan Google Sign-In, untuk `aud`
apa pun yang diminta pemilik akunnya: bila hanya orang yang boleh login,
periksa di klaimnya bahwa `azp` adalah salah satu client id Anda sendiri, dan
percayai `email` hanya bila `email_verified` bernilai true. Di Microsoft Entra ID, pakai URL dan
issuer satu tenant, bukan milik `common`: issuer yang boleh ditandatangani
tiap kunci di sana tertulis di key set, dan `JwksVerifier` tidak membacanya.
Verifier juga tidak menanyakan token ke provider, jadi user yang
dinonaktifkan setelah login tetap lolos sampai `exp`.

**Kuncinya** diambil saat pertama dipakai dan disimpan selama sisa
`Cache-Control: max-age`-nya atau, bila tidak ada, sampai `Expires`-nya
(dikurangi umurnya: `Age`, atau waktu sejak `Date`-nya bila itu lebih besar), paling lama satu hari, atau selama satu menit (`refetchInterval`) bila ada `no-store` atau `no-cache`.
Token dengan `kid` yang tidak dikenal memicu pengambilan ulang, karena
provider merotasi kunci, tetapi paling cepat 10 detik setelah pengambilan
terakhir (seperenam `refetchInterval`), siapa pun pengirimnya. Jadi nama
kunci karangan membuat tiap isolate menanyai provider paling banyak 6 kali
per menit (12 kali selama belum memegang satu kunci pun, misalnya provider
tidak terjangkau sejak server dinyalakan), dan kunci baru ditolak paling lama
sekitar 10 detik setelah provider menyajikannya. `refetchInterval` di bawah
satu menit membuatnya bertanya lebih sering. Kunci yang diganti dengan `kid` yang sama baru
diketahui setelah masa simpan key set habis. `flush()` langsung melupakan
kuncinya, di isolate yang memanggilnya. Gunanya untuk kunci yang diketahui
sudah dicabut, bukan untuk dipanggil di alur request: setelah setiap
panggilan, provider ditanyai lagi.

Bila pengambilan gagal, kunci yang sudah ada tetap dipakai selama satu hari
(`maxStale`) dan sebuah peringatan dicatat di log. Request yang mengalami
kegagalan pertama menunggunya, paling lama `fetchTimeout` (10 detik);
percobaan berikutnya berjalan di latar belakang dan tidak menahan siapa pun.
Setelah satu hari itu, bila belum ada kunci, atau untuk `kid` yang tidak ada
di antara kunci yang dipegang, `verify` langsung melempar
`JwtKeysUnavailableException`, sampai ada request setelah pengambilan yang
berhasil. Ini sebuah `JwtException`,
jadi kode yang menangkap `JwtException` menolak tokennya; tangkap yang ini
lebih dulu untuk menjawab `503`. Guard JWT (`auth.jwt`) tidak pernah
mengalaminya: guard itu memeriksa tokennya sendiri dengan kuncinya sendiri.

Pengambilannya ketat, karena key set menentukan siapa yang dipercaya
aplikasi: hanya https (`allowHttp: true` mengizinkan http, ke host mana pun:
pakai untuk provider di mesin lokal), redirect tidak diikuti, paling lama
`fetchTimeout`, paling besar 512 KiB, dan paling banyak 100 kunci. Kunci atau URL di
header token itu sendiri (`jwk`, `jku`, `x5u`) diabaikan, dan token tanpa
`kid` ditolak bila ada beberapa kunci yang mungkin dimaksud.

Simpan satu verifier per provider, sebagai `final` top-level atau singleton
di container: kuncinya disimpan di dalamnya, satu salinan per isolate dan per
container aplikasi.

Kunci RS256 (`RsaJwtKey`: 2048 sampai 8192 bit, eksponen 65537 atau lebih)
hanya memverifikasi: `JwtCodec` menolak menandatangani dengannya, dan
`JWT_ALGO=RS256` menghentikan boot, karena guard JWT menandatangani tokennya
sendiri, dengan HS256, EdDSA atau ES256. Verifikasinya murni Dart dan berjalan
di isolate request: setelah dikompilasi, sekitar 0,1 ms dengan kunci 2048 bit
dan 0,6 ms dengan 4096 bit di server yang kami ukur. `JsonWebKeySet.parse`
membaca dokumen JWKS secara mandiri (kunci tanda tangan RS256, ES256 dan
EdDSA; selain itu dilewati), untuk kunci yang Anda muat sendiri dan sebuah
`JwtCodec`, yang kemudian Anda beri `issuer`, `audience` dan
`requiredClaims: ['exp']`.

## Hashing
<!-- sha256:42e37a4513e3 -->

`Hash.make` / `Hash.check` berjalan di compute isolate. Driver: `bcrypt`
(default, cost 12, `$2y$` seperti Laravel), `argon2id`, dan `pbkdf2`.
`Hash.check` mendeteksi driver dari hash-nya. Dengan `HASH_VERIFY=true`
(default), `Hash.check` menolak format asing kecuali keluarga yang kuat (bcrypt dan
argon2id), sehingga mengganti `HASH_DRIVER` di antara keduanya menjaga semua
password yang ada tetap valid, sementara `Hash.needsRehash` dan
`rehashPasswordIfRequired` meng-upgrade hash saat login. Tetap pakai bcrypt
selama aplikasi Laravel berbagi tabel users: secara default Laravel hanya
memverifikasi bcrypt.

Dengan `APP_ENV=testing`, cost yang tidak diatur lewat variabel diturunkan,
agar suite test tetap cepat: `BCRYPT_ROUNDS` 4 (nilai yang diatur
`phpunit.xml` Laravel), `ARGON_MEMORY` 1024 (KiB), `ARGON_TIME` 1, dan
`PBKDF2_ITERATIONS` 1000.

Satu batas berlaku untuk hash argon2id yang tersimpan: hash yang menyebut
memory lebih dari 256 MiB, atau lebih dari `ARGON_MEMORY` bila nilai itu
lebih besar, tidak dibaca. Login-nya gagal dan sebuah warning mencatatnya
(paling banyak satu per menit). Menaikkan `ARGON_MEMORY` membuat hash
seperti itu terbaca lagi, dan juga menaikkan memory setiap hash argon2id
yang baru.

Paling banyak `HASH_CONCURRENCY` hash berjalan bersamaan (bawaannya: sisa
dari isolate yang dijalankan VM pada saat yang sama untuk setiap isolate
HTTP, paling banyak bagian prosesor untuk isolate itu, atau 2 bila ada beberapa isolate HTTP, bagian itu lebih kecil, dan
jumlah prosesor serta batas itu memungkinkan:
[Deployment](deployment.md#isolate-yang-berjalan-pada-saat-yang-sama)),
masing-masing di isolate hangat yang dipakai ulang, sehingga
lonjakan login menunggu giliran alih-alih menjalankan satu isolate per
percobaan (dengan argon2id, 64 MiB per hash, cukup untuk menghabiskan
memori). Sampai `HASH_QUEUE` hash (1024; `0` untuk tanpa batas) menunggu,
masing-masing paling lama `HASH_QUEUE_TIMEOUT` (`30s`); lewat dari salah
satunya `Hash.make` dan `Hash.check` melempar `HashingSaturatedException`,
yang dijawab `503` dengan `Retry-After` 1 sampai 3 detik.

Di Linux, bcrypt dijalankan oleh library C milik sistem (`crypt_rn` dari
libxcrypt, implementasi yang juga dipakai PHP), sehingga biaya sebuah login
sama dengan di Laravel; di sistem lain, atau dengan
`DARAVEL_NATIVE_CRYPT=false` di environment proses (tidak dibaca dari `.env`),
implementasi Dart menghasilkan hash yang sama
sekitar 1,5 kali lebih lambat. Keduanya membaca hash `$2a$`, `$2b$`, dan
`$2y$`, dan memakai 72 byte pertama sebuah password, seperti PHP.

## Enkripsi
<!-- sha256:27bc2fbc2cab -->

`Crypt.encryptString` / `decryptString` menghasilkan payload Laravel
(`base64(json{iv, value, mac, tag})`) dengan kunci `APP_KEY`. Cipher-nya
adalah `APP_CIPHER`: `AES-256-CBC` (default, seperti Laravel;
encrypt-then-MAC dengan HMAC-SHA256) atau `AES-256-GCM`. Pakai nilai yang
sama dengan aplikasi Laravel mana pun yang berbagi data dengan Anda.
Dekripsi membaca cipher dari payload-nya (`tag` yang tidak kosong berarti
GCM), sehingga payload berbentuk mana pun bisa didekripsi, apa pun nilai
`APP_CIPHER`.
`APP_PREVIOUS_KEYS` memungkinkan rotasi kunci. Kode Anda sendiri yang
menandatangani dengan kunci itu (HMAC untuk kode atau token) membacanya
sebagai `Config.get<String>('app.key')` (`AppConfig.appKey`) atau
`env('APP_KEY')`, dan sebaiknya menolak kunci kosong; dengan
`APP_ENV=production` server tidak mau start tanpanya. `Crypt.encrypt`
membawa nilai
sebagai teks PHP `serialize()`, seperti `Crypt::encrypt` di Laravel: map atau
list yang dienkripsi di sini menjadi array di Laravel, dan sebaliknya (objek
PHP tiba sebagai `PhpObject`, sebuah case enum sebagai `PhpEnum`). Payload buatan Daravel 1.17 atau sebelumnya,
yang berisi JSON, tetap bisa didekripsi.

Di Linux, `libcrypto` milik sistem (OpenSSL 3, `libcrypto.so.3`) yang
mengerjakan enkripsi dan HMAC, termasuk HMAC token `HS256`: payload-nya sama,
dan request dengan cookie session terenkripsi lebih hemat sekitar 20 µs. Bila
pustaka itu tidak ada (`debian:bookworm-slim` baru memilikinya bila
`ca-certificates` atau `libssl3` dipasang), di sistem lain, atau dengan
`DARAVEL_NATIVE_CRYPT=false` di environment proses (tidak dibaca dari `.env`),
implementasi Dart yang mengerjakannya.

## Otorisasi
<!-- sha256:8b6c9c8de7ba -->

<!-- include: packages/daravel/test/docs/security_examples_test.dart#auth-policy -->
```dart
// lib/app/policies/post_policy.dart
final class PostPolicy extends Policy<Post> {
  const PostPolicy();

  @override
  bool create(Authenticatable? user) => user is User && user.isEditor;

  @override
  bool update(Authenticatable? user, Post post) =>
      user is User && user.id == post.userId;

  @override
  AuthResponse view(Authenticatable? user, Post post) =>
      user is User && user.id == post.userId
      ? const AuthResponse.allow()
      : const AuthResponse.denyAsNotFound(); // a 404 in place of the 403

  @override
  AuthResponse delete(Authenticatable? user, Post post) =>
      user is User && user.isEditor
      ? const AuthResponse.allow()
      : const AuthResponse.deny('Only an editor deletes a post.');
}
```
<!-- /include -->

Gate dan policy didaftarkan di `bootstrap/policies.dart`, yang diteruskan
`bootstrap/app.dart` ke `.withPolicies(registerPolicies)`:

<!-- include: packages/daravel/test/docs/security_examples_test.dart#auth-gates -->
```dart
// bootstrap/policies.dart
void registerPolicies(AuthorizationGate gate) {
  gate.define('publish', (user, _) => user is User && user.isEditor);
  gate.policy<Post>(const PostPolicy());
}
```
<!-- /include -->

`Gate.allows`, `Gate.denies`, `Gate.authorize` (403 dengan `This action is
unauthorized.`), dan middleware `Mw.can('update', ['post'])`
(`can:update,post`) bekerja seperti di Laravel. Method policy yang tidak Anda
tulis menolak, dan method yang ditulis `make:policy --model` menjawab `false`
sampai Anda mengubahnya.

`viewAny` dan `create` hanya menerima user, method lain menerima user dan
model; user bernilai `null` untuk tamu. Method policy, juga callback
`gate.define`, menjawab `true`, `false`, atau `AuthResponse` dengan sebuah
pesan, atau `Future` dari salah satunya; jawaban lain, termasuk `null`,
berarti menolak. Tulis tipe yang Anda kembalikan (`bool`, `Future<bool>`,
`AuthResponse`), seperti di atas. Ability tanpa model, seperti `create`,
ditanyakan dengan class-nya:

<!-- include: packages/daravel/test/docs/security_examples_test.dart#auth-gate-calls -->
```dart
final bool may = await Gate.allows('create', [Post]);
final AuthResponse answer = await Gate.inspect('delete', [post]);
await Gate.authorize('create', [Post]); // or a 403
```
<!-- /include -->

`allows` dan `denies` mengembalikan `Future<bool>`, jadi pakai `await`;
`authorize` dan `inspect` mengembalikan `Future<AuthResponse>`. `Mw.can`
hanya meneruskan parameter route, jadi periksa `create` di handler.

Jawaban 403 memberi tahu orang luar bahwa barisnya ada.
`AuthResponse.denyAsNotFound()` menjawab 404 dengan `Not Found`, dan
`AuthResponse.denyWithStatus(423, 'Locked for now.')` menjawab status lain
dari 400 sampai 599, dari mana pun ability itu ditanyakan: `Gate.authorize`,
`Mw.can`, sebuah hook `before`, dan form request yang `authorize`-nya menunggu
`Gate.authorize`. Penolakan adalah jawaban: tidak ada yang dicatat sebagai
error, `503` pun tidak. Policy juga boleh melempar
`AuthorizationException.withStatus(404)`; `Gate.allows` dan `Gate.inspect`
menganggap yang dilemparnya sebagai penolakan.

Statusnya saja tidak menyembunyikan barisnya, begitu juga di Laravel: model
yang diikat route dan tidak ditemukan menjawab `No query results for model
[App\Models\Post] 8`, sedangkan penolakan menjawab `Not Found`. Pesan di
policy tidak membuat keduanya sama. Bila orang luar tidak boleh melihat
bedanya, daftarkan renderer yang menulis satu body untuk semua 404:

<!-- include: packages/daravel/test/docs/security_examples_test.dart#auth-hidden-404 -->
```dart
// bootstrap/app.dart
builder.withExceptions((exceptions) {
  exceptions.render<HttpException>(
    (error, request) => error.status == 404
        ? Response.json({'message': 'Not Found'}, status: 404)
        : null,
  );
});
```
<!-- /include -->

Hook `gate.before` yang mengembalikan sesuatu memutuskan pemeriksaannya. Hook
`gate.after` melihat setiap hasil. Hook itu mengizinkan hanya bila tidak ada yang
menjawab, seperti di Laravel: ability-nya tidak didefinisikan, atau callback atau
method policy-nya mengembalikan `null` atau tidak ditulis. Hook itu juga bisa
menolak yang tadinya diizinkan, yang diabaikan Laravel; sebuah penolakan tetap
seperti adanya.

## Padanan Laravel
<!-- sha256:5fe6dbabfffe -->

Bagian lain dari Laravel yang ikut didukung, beserta API yang bisa dicari di pub.dev.

| Laravel | Daravel | API | Catatan |
| :-- | :-- | :-- | :-- |
| `$user->currentAccessToken()->delete()` | `await Auth.tokenGuard().revokeCurrent()` | `TokenGuard.revokeCurrent` |  |
| `$user->tokenCan('posts:read')` | `await Auth.tokenGuard().tokenCan('posts:read')` | `TokenGuard.tokenCan` |  |
