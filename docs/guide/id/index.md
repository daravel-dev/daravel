<!-- source: index.md -->
<!-- sha256:7dd29fd68cb6 -->
# Dokumentasi Daravel

Daravel adalah framework backend untuk Dart yang mengikuti filosofi Laravel
dan dikompilasi menjadi bundle native AOT. Jika Anda mengenal
Laravel, Anda sudah tahu letak semuanya: route, controller, form request,
model ala Eloquent, migrasi, queue, scheduler, dan `artisan` (di sini
`dartisan`).

Laravel dan Daravel dirancang untuk **berjalan berdampingan di database yang
sama**. JSON error dan paginasi, token Sanctum, hash bcrypt, payload `Crypt`,
dan tabel-tabel framework memakai format Laravel, dan sebuah suite
konformansi menjaganya tetap begitu. Lihat [Koeksistensi dengan
Laravel](laravel-coexistence.md).

Paket resminya adalah `daravel`, `dartisan_cli`, `daravel_test`,
`daravel_lints`, `daravel_mysql`, `daravel_sqlite`, `daravel_postgres`,
`daravel_redis`, `daravel_session`, `daravel_permission`, `daravel_activitylog`,
`daravel_excel`, `daravel_log_viewer`, `daravel_pulse`, `daravel_payments`,
`daravel_medialibrary`, dan
`daravel_teorion`,
dirilis bersama oleh publisher
terverifikasi [`framework.daravel.dev`](https://pub.dev/publishers/framework.daravel.dev)
di pub.dev; hanya paket dari publisher itu yang merupakan bagian dari
proyek ini. Daravel berjalan di server Linux, macOS, dan Windows (pub.dev
juga mencantumkan Flutter, karena paketnya Dart murni).

## Mengapa Daravel?
<!-- sha256:bcbfb495b3e5 -->

![Graf node runtime Daravel. Client mencapai reverse proxy lewat HTTPS; proxy meneruskan HTTP ke port 8000, yang di-bind oleh setiap worker isolate dengan shared: true, sehingga sistem operasi memberikan setiap koneksi ke satu worker. Setiap worker menjalankan router, middleware, dan handler, memberi setiap request scope Zone untuk facade Auth, DB, Cache, dan Log serta DB.transaction, dan membuka koneksi database sendiri. Di main isolate, supervisor menjalankan, menjalankan ulang, menuntaskan, dan me-restart worker, dan coordinator menjaga rate limit fixed-window, nilai dan lock cache store process, denylist JWT, metrik gabungan, fan-out broadcast, dan anggota presence untuk semua worker. Redis atau database bersifat opsional, untuk beberapa server atau --processes.](../../brand/svg/daravel-runtime.svg)

*Setiap worker mem-bind port 8000 dengan `shared: true`, sehingga sistem
operasi, bukan supervisor, yang memberikan setiap koneksi ke sebuah worker.
Supervisor dan coordinator berada di main isolate; dengan `--processes=P`,
masing-masing dari P proses punya coordinator sendiri.*

1. **Satu bundle native**: kode mesin AOT dengan SQLite terbawa; server tidak
   membutuhkan runtime maupun source code ([Deployment](deployment.md)).
2. **Tanpa reflection, tanpa `build_runner`**: generator menulis Dart biasa
   ke registry yang eksplisit.
3. **Semua core di satu port**: supervisor dengan worker isolate dan
   coordinator untuk lock, cache, dan rate limit, tanpa Redis.
4. **State request tetap di request-nya**: scope `Zone` untuk request, job,
   dan command; transaksi yang sadar zone.
5. **Berjalan berdampingan dengan Laravel** di database yang sama
   ([koeksistensi](laravel-coexistence.md),
   [migrasi](migrating-from-laravel.md)).
6. **Route yang mendokumentasikan dirinya sendiri**: `.validates()` dan
   `.returns()` menegakkan 403/422 dan menghasilkan OpenAPI 3.1
   ([Routing](routing.md)).
7. **Pengaman bawaan**: hashing di compute isolate, lint AST, serta suite
   [keamanan](security.md) dan konformansi.

Angka performa berasal dari harness yang bisa direproduksi, bukan dari klaim
([Performa](performance.md), [Benchmark](benchmarks.md)).

## Panduan
<!-- sha256:e2b9edede985 -->

1. [Memulai](getting-started.md): instalasi, membuat proyek, menjalankan, build.
2. [Routing](routing.md): route, grup, middleware, resource, rate limit.
3. [Validasi](validation.md): rule, form request, format 422.
4. [Database](database.md): migrasi, query builder, model, paginasi.
5. [Query filter](query-filters.md): listing yang difilter, dimuat, diurutkan, dan dipaging dari query string, dengan format laravel-teorion.
6. [Replikasi SQLite](sqlite-replication.md): database di-stream ke S3 setiap kali berubah dan di-restore saat container menyala, seperti Litestream.
7. [Respons dan resource](responses.md): JSON, API resource, error.
8. [Autentikasi dan otorisasi](auth.md): token, JWT, hashing, Crypt, gate.
9. [Session, cookie, dan CSRF](sessions.md): session yang kompatibel dengan Laravel di file atau tabel `sessions`, cookie terenkripsi, dan token CSRF.
10. [Role dan permission](permissions.md): role di database pada tabel spatie/laravel-permission, middleware, dan gate.
11. [Activity log](activitylog.md): siapa mengubah apa pada model Anda, dan aktivitas yang dicatat manual, di tabel spatie/laravel-activitylog.
12. [Log viewer](log-viewer.md): halaman yang membaca file log dari ujungnya, memfilter, dan mengikutinya secara live, dengan data rahasia disensor.
13. [Pulse](pulse.md): dashboard tentang apa yang sedang dikerjakan aplikasi (request, request dan query lambat, exception, queue dan job) dari semua worker isolate.
14. [Cache, event, queue, penjadwalan](background.md).
15. [Mail dan notifikasi](mail.md): SMTP, mailable, serta notifikasi mail dan database.
16. [Broadcasting](broadcasting.md): Laravel Echo, protokol Pusher seperti Reverb, channel private dan presence.
17. [Excel dan CSV](excel.md): ekspor dan impor dengan concern Laravel Excel, di-stream dengan memori konstan, impor tervalidasi dengan nomor baris.
18. [Media library](medialibrary.md): file dan gambar yang dilekatkan ke model di tabel media Spatie, dengan konversi gambar murni Dart.
19. [Pembayaran](payments.md): Midtrans, Xendit, dan Stripe di balik satu API, dengan webhook yang diverifikasi dan diterapkan tepat sekali.
20. [LiveKit](livekit.md): kelas video dan rapat lewat WebRTC: access token, room dan participant, webhook yang terverifikasi.
21. [Google](google.md): Google Calendar user lewat OAuth dengan refresh, service account, event dengan tamu dan link Google Meet.
22. [Teobiefy](teobiefy.md): payload API terenkripsi yang kompatibel dengan protokol teobiefy v1 di Laravel (handshake X25519, ChaCha20-Poly1305).
23. [Redis](redis.md): cache, lock, rate limit, queue, dan broadcasting lintas server, saat satu server tidak cukup.
24. [String, helper, dan koleksi](helpers.md): `Str`, `retry`, `once`, `pluck`, ...
25. [HTTP client](http-client.md): request keluar dengan `Http`, retry, dan `Http.fake()`.
26. [Client Flutter](flutter-client.md): client bertipe yang dihasilkan dari route, dengan validasi di perangkat.
27. [Testing](testing.md): `TestClient`, helper database, fake, konformansi.
28. [Deployment](deployment.md): bundle native, Docker, Cloud Run, VPS (systemd + Caddy).
29. [Koeksistensi dengan Laravel](laravel-coexistence.md): kontrak kompatibilitas.
30. [Migrasi dari Laravel](migrating-from-laravel.md): pindahkan endpoint satu per satu di balik proxy.
31. [Keamanan](security.md): default yang aman dan suite keamanan.
32. [Performa](performance.md): harness benchmark.
33. [Operasional](operations.md): isolate, koneksi database, load shedding, metrik, dan shutdown di production.
34. [Benchmark](benchmarks.md): Daravel dibandingkan dengan Laravel Octane dan klasik, serta cara mereproduksinya.
35. [Tabel paritas Laravel ⇄ Daravel](../parity.md) (dihasilkan otomatis, dalam bahasa Inggris).

English: [Daravel documentation](../index.md).

Contoh kode di panduan ini disalin dari file yang dikompilasi dan diuji
(`packages/daravel/test/docs/guide_examples_test.dart`) oleh
`dart run tool/docs/generate.dart`, sehingga tidak bisa usang.
