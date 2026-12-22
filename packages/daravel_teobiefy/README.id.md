<!-- source: README.md -->
<!-- sha256:be64b663a860 -->
<img src="https://raw.githubusercontent.com/daravel-dev/daravel/main/docs/brand/png/daravel-icon-128.png" alt="Daravel" width="64" align="right">

# daravel_teobiefy

[English](https://github.com/daravel-dev/daravel/blob/main/packages/daravel_teobiefy/README.md) · Bahasa Indonesia

Payload API terenkripsi untuk [Daravel](https://pub.dev/packages/daravel),
kompatibel dengan protokol teobiefy v1 seperti yang diimplementasikan sebuah
API Laravel: client web dan mobile dari API tersebut bisa berkomunikasi dengan backend Daravel tanpa
perubahan. Handshake X25519 (`crypto_kx` dari libsodium) memberi setiap
client sepasang kunci sesi; payload disegel dengan ChaCha20-Poly1305 IETF.

```bash
dart pub add daravel_teobiefy
```

`Application.configure(...).withTeobiefy()` membaca `LIBSODIUM_SESSION_TTL`
dan lainnya. Route handshake memberi client sesinya, dan `data` dari
jawaban di belakang `teobiefy` keluar dalam keadaan terenkripsi (`jwt`
adalah middleware autentikasi milik aplikasi sendiri):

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

- Pertukaran kunci dan cipher-nya dicek terhadap vector buatan libsodium
  (sodium PHP); frame zstd-nya dicek dengan `zstd` referensi.
- Tanpa sesi, jawabannya `409 SESSION_KEY_REQUIRED`, tidak pernah data
  polos.
- Sesi tetap berlaku di beberapa worker isolate (store cache `process` bila
  store default menyimpan salinan per isolate).

Agar sebagian route menjawab terbuka, seperti API Laravel yang hanya
mengenkripsi route yang ada di daftar nama route-nya, berikan `withTeobiefy`
route yang jawabannya dienkripsi. Request tetap didekripsi di setiap route
di belakang `teobiefy`; tanpa `encryptResponse` setiap jawaban yang punya
`data` dienkripsi:

```dart
.withTeobiefy(
  encryptResponse: (request) =>
      Teobiefy.routeIs(request, const ['posts.show', 'comments.*']),
)
```

`Teobiefy.routeIs` adalah `$request->routeIs()` Laravel. Panduannya
menjelaskan apa yang terbuka dalam jawaban tanpa enkripsi, dan bentuk
denylist yang menjaga route baru dan route tanpa nama tetap dienkripsi.

Untuk API yang client-nya membuka envelope OpenSSL `{data_enc, iv}`
(`openssl_encrypt(json_encode($data), 'aes-256-cbc', $key, OPENSSL_RAW_DATA, $iv)`
dengan kunci statis), `withTeobiefyAesCbc()` membaca kunci dari
`OPENSSL_KEY` dan `teobiefy.aes` menyegel `data` pada route yang Anda pilih
(`:body` untuk seluruh body, `:decrypt` untuk membuka envelope request).
Mode ini tidak punya MAC: hanya untuk kompatibilitas legacy, dicek terhadap
NIST SP 800-38A dan `openssl enc`.

```dart
router.post('/admin/v1/user/login', AuthController.login)
    .middleware(const ['teobiefy.aes']); // {status, message, data_enc, iv}
```

Dokumentasi: <https://github.com/daravel-dev/daravel/blob/main/docs/guide/id/teobiefy.md>.

## Lisensi dan merek dagang
<!-- sha256:c4d2d4971ded -->

MIT. "Laravel" adalah merek dagang Laravel Holdings Inc.; "Dart" adalah
merek dagang Google LLC. Daravel adalah proyek independen, tidak berafiliasi
dengan atau didukung oleh mereka.
