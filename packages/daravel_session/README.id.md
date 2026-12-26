<!-- source: README.md -->
<!-- sha256:c5379f06b0d5 -->
<img src="https://raw.githubusercontent.com/daravel-dev/daravel/main/docs/brand/png/daravel-icon-128.png" alt="Daravel" width="64" align="right">

# daravel_session

[English](https://github.com/daravel-dev/daravel/blob/main/packages/daravel_session/README.md) · Bahasa Indonesia

Session yang kompatibel dengan Laravel untuk [Daravel](https://pub.dev/packages/daravel):
id session di dalam cookie terenkripsi, atribut di file atau di tabel
`sessions` Laravel sebagai teks PHP `serialize()`, dan proteksi CSRF.
Aplikasi Laravel dan aplikasi Daravel dengan `APP_KEY` dan penyimpanan yang
sama berbagi session, cookie, dan token seorang pengunjung.

```bash
dart pub add daravel_session
```

```dart
// bootstrap/app.dart
import 'package:daravel_session/daravel_session.dart';

Application createApp() =>
    Application.configure(basePath: '.')
        .withSession()
        .withMigrations([...migrations, const CreateSessionsTable()])
        .withRouting(
          web: (router) {
            router.get('/cart', (request) => request.session.get('cart'));
          },
        )
        .create();
```

`withSession()` mendaftarkan middleware `encrypt_cookies`, `session`, dan
`csrf` serta grup `web` yang menjalankannya dalam urutan Laravel
(`EncryptCookies`, `StartSession`, `VerifyCsrfToken`). Route
`withRouting(web:)` menjalankan grup ini, seperti `routes/web.php` di
Laravel, kecuali route itu sendiri menyebut grup ini atau salah satu
entrinya (maka setiap route menjalankan apa yang disebutnya, seperti sebelum
1.29); route lain menyebutnya: `router.group(routes, middleware: ['web'])`.

```dart
final session = request.session;   // atau Session.current
session.put('cart.items', ['a']);
session.flash('status', 'Saved.');
session.token;                     // token CSRF
await session.regenerate();
await session.invalidate();        // logout
```

- `SESSION_DRIVER=database|file|array` (default `database`), `SESSION_LIFETIME=120`,
  `SESSION_COOKIE` (`<nama app>_session`), `SESSION_SECURE_COOKIE` (`true`
  bila tidak diisi dan `APP_URL` memakai `https`),
  `SESSION_SAME_SITE=lax`, seperti `config/session.php` Laravel.
- Cookie dienkripsi dengan `Crypt` dan prefix nilai Laravel; cookie yang
  gagal didekripsi dibuang.
- `POST`, `PUT`, `PATCH`, dan `DELETE` butuh token (`_token`, `X-CSRF-TOKEN`,
  atau `X-XSRF-TOKEN`); cookie `XSRF-TOKEN` di-set pada setiap respons;
  ketidakcocokan dijawab `419 CSRF token mismatch.`
- Login memakai session guard, `auth.session<User>('web', provider)` di
  `withAuth`, dengan key session Laravel dan cookie "remember me":
  `guard.attempt(credentials, remember: true)`.
- `.withSession(authenticateSessions: true)` mengakhiri session lain milik user
  begitu password-nya diganti, seperti `AuthenticateSession` milik Laravel. Tanpa
  itu session tersebut tetap berjalan; `dartisan install session` menuliskannya.

Panduan: [Session, cookie, dan CSRF](https://daravel.dev/docs/1.x/id/sessions.html).
Belum tercakup: driver `cookie`, `ViewErrorBag`, dan session blocking. Route
polling bisa memakai session read-only sebagai ganti blocking:
`.middleware(['session.read'])` memuat session dan tidak menulis apa pun
kembali.
