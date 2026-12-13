<img src="https://raw.githubusercontent.com/daravel-dev/daravel/main/docs/brand/png/daravel-icon-128.png" alt="Daravel" width="64" align="right">

# daravel_teobiefy

English · [Bahasa Indonesia](https://github.com/daravel-dev/daravel/blob/main/packages/daravel_teobiefy/README.id.md)

Encrypted API payloads for [Daravel](https://pub.dev/packages/daravel),
compatible with teobiefy's protocol v1 as a Laravel API implements it: the
API's web and mobile clients talk to a Daravel backend unchanged. An X25519 handshake
(libsodium's `crypto_kx`) gives each client a pair of session keys;
payloads are sealed with ChaCha20-Poly1305 IETF.

```bash
dart pub add daravel_teobiefy
```

`Application.configure(...).withTeobiefy()` reads `LIBSODIUM_SESSION_TTL`
and the rest. The handshake route gives a client its session, and the
`data` of the answers behind `teobiefy` leaves encrypted (`jwt` is the
application's own authentication middleware):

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

- The key exchange and the cipher are checked against vectors made by
  libsodium (PHP's sodium); the zstd frames against the reference `zstd`.
- No session means `409 SESSION_KEY_REQUIRED`, never plain data.
- Sessions survive several worker isolates (the `process` cache store when
  the default keeps a copy per isolate).

To answer some routes in clear, as a Laravel API that encrypts only the
routes it lists by name, give `withTeobiefy` the routes whose answers are
encrypted. Requests are still decrypted on every route behind `teobiefy`;
without `encryptResponse` every answer with `data` is encrypted:

```dart
.withTeobiefy(
  encryptResponse: (request) =>
      Teobiefy.routeIs(request, const ['posts.show', 'comments.*']),
)
```

`Teobiefy.routeIs` is Laravel's `$request->routeIs()`. The guide explains
what an answer in clear gives away, and the denylist form that keeps new
and unnamed routes encrypted.

For an API whose clients open an OpenSSL `{data_enc, iv}` envelope instead
(`openssl_encrypt(json_encode($data), 'aes-256-cbc', $key, OPENSSL_RAW_DATA, $iv)`
with a static key), `withTeobiefyAesCbc()` reads the key from `OPENSSL_KEY`
and `teobiefy.aes` seals the `data` of selected routes (`:body` for the
whole body, `:decrypt` to open request envelopes). It has no MAC: legacy
compatibility only, checked against NIST SP 800-38A and `openssl enc`.

```dart
router.post('/admin/v1/user/login', AuthController.login)
    .middleware(const ['teobiefy.aes']); // {status, message, data_enc, iv}
```

Documentation: <https://github.com/daravel-dev/daravel/blob/main/docs/guide/teobiefy.md>.

## License and trademarks

MIT. "Laravel" is a trademark of Laravel Holdings Inc.; "Dart" is a
trademark of Google LLC. Daravel is an independent project, not affiliated
with or endorsed by any of them.
