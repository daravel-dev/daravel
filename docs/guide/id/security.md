<!-- source: security.md -->
<!-- sha256:70d5ba60882d -->
# Keamanan Sistem (Security Guide)

Pelaporan kerentanan keamanan secara privat dijelaskan pada berkas
[SECURITY.md](https://github.com/daravel-dev/daravel/blob/main/SECURITY.md).

Daravel dirancang dengan arsitektur **Secure-by-Default** dan prinsip *defense-in-depth*. Daravel tidak membebankan konfigurasi keamanan rumit kepada developer secara manual; sistem secara otomatis menegakkan batasan keamanan sejak tahap kompilasi, saat server *booting*, hingga pada setiap siklus request HTTP.

---

## Standar Keamanan Bawaan (Secure by Default)
<!-- sha256:d89d515f92c4 -->

| # | Fitur Keamanan | Perilaku Bawaan | Komponen Penegak |
| :-- | :-- | :-- | :-- |
| 1 | **Production Debug Guard** | `APP_DEBUG=true` pada `APP_ENV=production` otomatis menghentikan server saat booting | `ConfigValidator` |
| 2 | **Kekuatan Kunci Enkripsi** | `APP_KEY` wajib 32 byte (`base64:...`) untuk AES-256; kunci dengan panjang lain menghentikan boot. Begitu juga satu byte yang diulang 32 kali, yang hanya diterima `APP_ENV=testing`, dengan peringatan | `ConfigValidator`, `Encrypter` |
| 3 | **CORS Lockdown** | Browser tidak mendapat akses dari origin lain sampai Anda memasang `CorsMiddleware` dan mendaftarkannya; wildcard `*` dengan kredensial ditolak | `CorsMiddleware` |
| 4 | **Header Keamanan HTTP** | Starter template memasang `X-Content-Type-Options: nosniff`, `Referrer-Policy`, `X-Frame-Options: DENY` (hanya untuk HTML), HSTS pada HTTPS, serta [Content-Security-Policy](#content-security-policy) dengan nonce per request bila dikonfigurasi | `SecurityHeadersMiddleware` |
| 5 | **Isolasi Header Bersih (v1.4.1)** | Menghapus default header `dart:io` dan mengganti nilai per-request agar tidak terjadi akumulasi header berulang | `ServerEngine`, `Response` |
| 6 | **Pencegahan Abuse & Brute Force** | Starter template membatasi login (5x/menit per email huruf kecil + IP) dan register (5x/menit per IP) | `bootstrap/app.dart` |
| 7 | **Sanitasi Log Audit** | Password, token, dan data rahasia disamarkan menurut nama key-nya di context log, bukan di dalam teks pesan; access log tidak memuat request body | `Logger` |
| 8 | **Proteksi File Upload** | Tipe MIME dibaca dari *magic bytes* konten asli (bukan ekstensi file), file PHP ditolak oleh aturan `mimes`, `mimetypes`, dan `extensions`, path tidak bisa keluar dari disk | `detectMimeType`, `normalizeDiskPath` |
| 9 | **Pencegahan User Enumeration** | Pesan error autentikasi generik; satu pemeriksaan password per login yang gagal, terhadap hash tersimpan bila akun punya hash yang bisa diperiksa dan selain itu terhadap hash tiruan (*dummy hash*) dengan driver dan cost yang dikonfigurasi | `HashManager.checkLogin`, `equalizeLoginTiming` |
| 10 | **Audit Kesiapan Produksi** | Perintah `dartisan doctor --production` memeriksa konfigurasi sebelum aplikasi dirilis | `dartisan_cli` |

```mermaid
flowchart TD
    ClientReq["Permintaan HTTP Klien"] --> TLS["TLS Termination / HSTS Check"]
    TLS --> ProxyGuard["TrustProxiesMiddleware\n(Abaikan X-Forwarded-* liar)"]
    ProxyGuard --> SecHeaders["SecurityHeadersMiddleware\n(nosniff, anti-clickjacking)"]
    ProxyGuard --> BodyGuard["BodyLimitsMiddleware\n(JSON dan form 1 MiB, lainnya 50 MiB, kedalaman JSON 64)"]
    BodyGuard --> RateLimit["RateLimiter Middleware\n(Batas kuota request O(1))"]
    RateLimit --> Pipeline["Controller & FormRequest"]
    Pipeline --> DB["Database (Prepared statements & quoted identifiers)"]
```

---

## Perlindungan Terhadap Pemalsuan IP (Anti-IP Spoofing)
<!-- sha256:cc4f4b79d331 -->

Saat berjalan di balik reverse proxy (seperti Google Cloud Run, AWS ALB, Nginx, atau Traefik), penyerang sering kali mencoba menyuntikkan header palsu `X-Forwarded-For` untuk melewati batas *rate limiting* atau memanipulasi geolokasi.

Daravel **secara ketat mengabaikan** header `X-Forwarded-*` secara default:
```dart
String get ip => _forwardedIp ?? remoteAddress;
```
Agar aplikasi mengenali IP klien asli melalui proxy yang sah, pasang `TrustProxiesMiddleware` dengan daftar blok IP subnet yang terpercaya:

<!-- include: packages/daravel/test/docs/foundation_examples_test.dart#security-trust-proxies -->
```dart
// bootstrap/app.dart
middleware.use([
  TrustProxiesMiddleware(
    proxies: ['10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16'],
    // What nginx sets with the usual proxy_set_header lines.
    headers: {ForwardedHeader.forwardedFor, ForwardedHeader.forwardedProto},
  ),
]);
```
<!-- /include -->
Percayai hanya header yang diisi atau ditimpa proxy Anda di setiap request: header yang diteruskan proxy tanpa diubah (nginx meneruskan `X-Forwarded-Host` dan `-Port` milik klien kecuali diperintah lain) membuat klien memilih host dan port. Atau isi `TRUSTED_PROXIES=10.0.0.0/8,172.16.0.0/12` dan `TRUSTED_HEADERS=for,proto` dan Daravel memasangnya untuk Anda ([Deployment](deployment.md#di-belakang-load-balancer), yang mencantumkan header yang diisi tiap proxy).

Request dari alamat di luar `proxies` tetap membawa header `X-Forwarded-*`-nya, tetapi header itu diabaikan: `request.ip`, skema, dan host tetap milik koneksinya, sehingga kuota *rate limiter* dan catatan audit tetap akurat.

Pemeriksaan yang sama menentukan apakah request id dari proxy diambil: dengan `REQUEST_ID_TRUST_HEADER` diisi, hanya id dari peer tepercaya di header itu yang menggantikan id server, dan hanya 8 sampai 128 karakter `A-Za-z0-9._-` ([Operasional](operations.md#request-id-dan-trace-context)).

---

## Framing Request
<!-- sha256:9ed1bc416803 -->

Sejak 1.29, engine bawaan `dart:io` menolak dengan `400` request yang framing body-nya ambigu, lalu menutup koneksinya: request yang membawa `Transfer-Encoding: chunked` bersama `Content-Length`, atau yang menyebut `chunked` lebih dari sekali, sebagaimana diizinkan RFC 9112. Sejak 1.37 juga request yang `Transfer-Encoding`-nya memuat karakter kontrol atau spasi tanpa pemisah (*no-break space*) di samping `chunked`, yang di HTTP bukan spasi (RFC 9110 §5.6.3). Untuk transfer coding yang tidak diakhiri `chunked`, `dart:io` sudah menutup koneksinya tanpa respons. Sejak 1.35 begitu juga untuk body chunked yang barisnya tidak berbentuk seperti di RFC 9112 (§7.1): baris yang hanya diakhiri LF, tanpa ukuran, dengan karakter kontrol di ekstensinya, dengan CR kedua di akhir, atau lebih dari 1 KB.

---

## Perbaikan Isolasi Header Respons (v1.4.1)
<!-- sha256:00fbccc90577 -->

Pada `dart:io` standar, instance `HttpServer` memulai setiap respons dengan menyalin map default header secara dangkal. Memanggil `response.headers.add()` pada server standar dapat mengakibatkan nilai header bertambah terus-menerus (`nosniff, nosniff, nosniff...`).

Pada Daravel `1.4.1`:
1. **Pembersihan Header Bawaan**: Server membersihkan `server.defaultResponseHeaders.clear()` saat *bind* socket.
2. **Semantik Ganti Nilai (*Replace*)**: `Response.writeTo()` mengganti nilai sebuah header dan tidak pernah menambahinya.
3. **Pemisahan Konteks Format**: Header `X-Frame-Options` hanya disertakan pada halaman HTML; respons JSON API tidak lagi terkena polusi header frame yang tidak relevan.
4. **Penghapusan Header Usang**: Header usang seperti `X-XSS-Protection` tidak lagi dikirimkan sesuai anjuran OWASP modern.

---

## Content-Security-Policy
<!-- sha256:ffaf0fa171bc -->

`SecurityHeadersMiddleware` tidak mengirim `Content-Security-Policy` kecuali
Anda memberikannya. Dengan `contentSecurityPolicy:`, middleware ini
menambahkan header tersebut pada respons HTML (jawaban JSON tidak
memerlukannya), dan mempertahankan policy yang sudah di-set oleh handler:

<!-- include: packages/daravel/test/docs/foundation_examples_test.dart#security-csp -->
```dart
// bootstrap/app.dart
final csp = Csp()
  ..defaultSrc(['self'])
  ..scriptSrc(['self', Csp.nonce]) // the request's 'nonce-...'
  ..styleSrc(['self', 'unsafe-inline'])
  ..imgSrc(['self', 'data:'])
  ..connectSrc(['self'])
  ..formAction(['self', 'https://pay.example.com'])
  ..frameAncestors(['none'])
  ..baseUri(['none']);

middleware.use([SecurityHeadersMiddleware(contentSecurityPolicy: csp)]);
```
<!-- /include -->

Builder ini memberi tanda kutip pada keyword (`self` dikirim sebagai
`'self'`, begitu pula `none`, `unsafe-inline`, `strict-dynamic`,
`sha256-...`, dan `nonce-...`) dan menulis host serta scheme
(`https://cdn.example.com`, `data:`) apa adanya. Source yang mengandung
spasi, `;`, `,`, atau tanda kutip yang tidak berpasangan akan melempar
exception, sehingga nilai dari konfigurasi tidak bisa menambahkan directive.
`directive(name, sources)` mencakup directive yang tidak punya method
sendiri. `Csp.strict()` adalah titik awal (`default-src 'self'`, script dan
style dengan nonce, gambar `data:`, `object-src`, `base-uri`, dan
`frame-ancestors` bernilai `'none'`, `form-action 'self'`), dan
`Csp(reportOnly: true)` mengirim policy sebagai
`Content-Security-Policy-Report-Only`, yang melaporkan pelanggaran tanpa
memblokir apa pun, untuk mencobanya lebih dulu di situs yang sedang berjalan.

**Nonce.** `Csp.nonce` mewakili `request.cspNonce`: 16 byte dari CSPRNG
dalam base64, dibuat saat pertama kali dibaca dan tetap sama selama request
tersebut, sehingga setiap halaman mendapat nonce baru. Pasang nonce ini pada
script dan style inline yang Anda tulis, dan keduanya akan berjalan tanpa
`'unsafe-inline'`:

<!-- include: packages/daravel/test/docs/foundation_examples_test.dart#security-nonce -->
```dart
router.get(
  '/',
  (request) =>
      Response.html('<script nonce="${request.cspNonce}">start()</script>'),
);
```
<!-- /include -->

**`form-action` dan redirect.** Chrome juga menerapkan `form-action` pada
redirect yang mengikuti `POST` sebuah form. Form yang jawabannya me-redirect
ke payment gateway atau identity provider akan diblokir kecuali host tersebut
tercantum di `form-action`, meskipun form itu sendiri mengirim ke situs Anda.

---

## Standar Kriptografi & Ketahanan Timing Attack
<!-- sha256:6894e2b51b27 -->

### Enkripsi Terautentikasi (Authenticated Encryption)
<!-- sha256:906d14e6507f -->
Class `Encrypter` di Daravel menggunakan skema **Encrypt-then-MAC** (`AES-256-CBC` + `HMAC-SHA256`) atau `AES-256-GCM` dengan authentication tag 128-bit:
* Komparasi MAC menggunakan fungsi **`constantTimeEquals(expected, actual)`** guna memitigasi serangan berbasis perbedaan waktu eksekusi (*timing attack*).
* IV dan Nonce dibuat menggunakan **`Random.secure()`** (CSPRNG tingkat OS).
* Mendukung rotasi kunci tanpa *downtime* melalui variabel `APP_PREVIOUS_KEYS`: kunci-kunci itu tetap mendekripsi dan memverifikasi signed URL, tetapi tidak pernah mengenkripsi atau menandatangani. Kunci-kunci itu tidak memverifikasi JWT: guard JWT hanya membaca `JWT_PREVIOUS_SECRETS`, sehingga kunci lama memverifikasi token hanya bila dicantumkan juga di sana ([Autentikasi](auth.md#merotasi-secret-hs256)).

### Dummy Hash Timing Equalizer
<!-- sha256:4480b8d4a59c -->
Login yang gagal lewat `ModelUserProvider` memakan satu pemeriksaan password. Pemeriksaan berjalan terhadap hash tersimpan akun bila akun punya hash yang bisa diperiksa, dan selain itu terhadap hash tiruan dengan driver dan cost yang dikonfigurasi. Biaya sebuah pemeriksaan mengikuti parameter hash yang diperiksa: akun yang hash tersimpannya dibuat dengan parameter lain daripada yang dikonfigurasi dijawab dalam waktu yang berbeda, sampai login yang berhasil meng-hash ulang password-nya. Dengan provider lain, login yang tidak menemukan akun menjalankan pemeriksaan itu hanya bila dikirimi credential berupa string yang namanya mengandung `password`, di `HashManager` dari container; biaya pemeriksaan akun yang ditemukan ditentukan provider itu sendiri ([Autentikasi](auth.md#personal-access-token-sanctum)).

---

## Suite Pengujian Keamanan Terotomatisasi
<!-- sha256:0bca4aac2fb6 -->

Suite regresi keamanan dijalankan di CI. Yang diuji antara lain:

* **SQL Injection**: Payload SQLi OWASP tetap menjadi data: nilai di-bind, dan payload yang dipakai sebagai nama kolom di-quote.
* **Header Palsu**: `X-Forwarded-*` dari peer yang tidak dipercaya diabaikan; CR dan LF di nilai header ditolak.
* **Token**: JWT yang diubah, kedaluwarsa, atau memakai `alg: none`, dan personal access token yang kedaluwarsa, ditolak.
* **JSON Bomb & ReDoS**: Kedalaman JSON dibatasi maksimal 64 tingkat dengan `BodyLimitsMiddleware`, body JSON dan form dibatasi 1 MiB dan body lain 50 MiB, dan aturan pola bawaan berjalan dalam waktu linear $O(n)$.
* **Path Traversal**: Path storage tidak bisa keluar dari root disk-nya.

Jalankan suite uji keamanan secara lokal:
```bash
cd packages/daravel && dart test --tags security
```

## Mengaudit server yang sedang berjalan
<!-- sha256:b087f1fa0f26 -->

Suite di atas menguji framework. `dartisan security:audit` memeriksa
deployment: command ini mengirim request tunggal yang aman ke server yang
sedang berjalan (tanpa banjir request, tanpa request yang menulis) dan
melaporkan konfigurasi yang keliru, beserta cara memperbaikinya.

```bash
dartisan security:audit                                   # APP_URL
dartisan security:audit --target=https://staging.example.com --json-path=/api/orders
dartisan security:audit --format=sarif --output=reports/audit.sarif
```

| Pemeriksaan | Menemukan |
| :-- | :-- |
| `DARAVEL-SEC-001` | `X-Content-Type-Options`, `Referrer-Policy`, perlindungan framing pada HTML, HSTS pada HTTPS yang tidak ada |
| `DARAVEL-SEC-002` | Versi di `Server` atau `X-Powered-By` |
| `DARAVEL-SEC-003` | `.env`, `.git`, database SQLite, log, atau `pubspec.yaml` yang tersaji |
| `DARAVEL-SEC-004` | Path traversal ke `.env` (`/..%2f.env`) |
| `DARAVEL-SEC-005` | `TRACE` yang memantulkan request |
| `DARAVEL-SEC-006` | Injeksi CRLF ke header respons |
| `DARAVEL-SEC-007` | Stack trace di respons error (`APP_DEBUG=true`) |
| `DARAVEL-SEC-008` | Route yang gagal pada JSON yang sangat dalam (dengan `--json-path`) |
| `DARAVEL-SEC-009` | CORS yang memantulkan origin apa pun, lebih buruk bila dengan credentials |
| `DARAVEL-SEC-010` | Cookie tanpa `HttpOnly`, `SameSite`, atau `Secure` di HTTPS |
| `DARAVEL-SEC-011` | `/metrics` tanpa `METRICS_TOKEN` |
| `DARAVEL-SEC-012` | Log viewer tanpa autentikasi |
| `DARAVEL-SEC-013` | Host publik yang disajikan lewat HTTP biasa |
| `DARAVEL-SEC-014` | Script atau stylesheet dari origin lain (CDN) tanpa `integrity` di halaman |

Hanya konten yang membuktikan kebocoran yang dihitung (`.env` yang tersaji
harus berisi `APP_KEY=` atau sejenisnya), sehingga halaman catch-all yang
menjawab 200 tidak dianggap temuan. `--only=003,011` menjalankan sebagian
pemeriksaan. Command ini keluar dengan kode 1 bila ada temuan yang mencapai
`--severity` (default `high`), dan bila tidak satu pemeriksaan pun bisa
berjalan (tidak ada yang menjawab), sehingga bisa menjadi gate deployment;
laporan SARIF menampilkan temuan di GitHub code scanning:

```yaml
- run: dart run bin/dartisan.dart security:audit --target=https://staging.example.com --format=sarif --output=audit.sarif
- uses: github/codeql-action/upload-sarif@v3
  if: always()
  with:
    sarif_file: audit.sarif
```

Audit hanya server yang Anda jalankan atau boleh Anda uji.

## Padanan Laravel
<!-- sha256:4f729d10fd02 -->

Bagian lain dari Laravel yang ikut didukung, beserta API yang bisa dicari di pub.dev.

| Laravel | Daravel | API | Catatan |
| :-- | :-- | :-- | :-- |
| `Crypt::encryptString / decryptString` | `await Crypt.encryptString / decryptString` | `Crypt.decryptString` | Kompatibel per byte dengan APP_CIPHER=AES-256-CBC atau AES-256-GCM. |
| `php artisan env:encrypt / env:decrypt` | `dartisan env:encrypt / env:decrypt` | `EnvironmentEncrypter` | File .env.encrypted yang sama; didekripsi di memori saat boot. |
