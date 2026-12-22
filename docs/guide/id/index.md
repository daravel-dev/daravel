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
<!-- sha256:4a3b8d7934f8 -->

1. [Memulai](getting-started.md): instalasi, membuat proyek, menjalankan, build.
2. [Konfigurasi](configuration.md): environment, `.env`, pengaturan bertipe, dan file terenkripsi.
3. [Arsitektur](architecture.md): siklus request, container, registry, isolate, dan zone, di bagian yang berbeda dari Laravel.
4. [dartisan](dartisan.md): CLI-nya: command, generator, `dartisan check`, dan server MCP untuk coding agent.
5. [Routing](routing.md): route, grup, middleware, resource, rate limit.
6. [Validasi](validation.md): rule, form request, format 422.
7. [Database](database.md): migrasi, query builder, model, paginasi.
8. [ORM](orm.md): model, kolom dan relasi bertipe, eager loading, cast, scope, event.
9. [Query filter](query-filters.md): listing yang difilter, dimuat, diurutkan, dan dipaging dari query string, dengan format laravel-teorion.
10. [Replikasi SQLite](sqlite-replication.md): database di-stream ke S3 setiap kali berubah dan di-restore saat container menyala, seperti Litestream.
11. [Respons dan resource](responses.md): JSON, API resource, error.
12. [Autentikasi dan otorisasi](auth.md): token, JWT, hashing, Crypt, gate.
13. [Session, cookie, dan CSRF](sessions.md): session yang kompatibel dengan Laravel di file atau tabel `sessions`, cookie terenkripsi, dan token CSRF.
14. [Role dan permission](permissions.md): role di database pada tabel spatie/laravel-permission, middleware, dan gate.
15. [Activity log](activitylog.md): siapa mengubah apa pada model Anda, dan aktivitas yang dicatat manual, di tabel spatie/laravel-activitylog.
16. [Log viewer](log-viewer.md): halaman yang membaca file log dari ujungnya, memfilter, dan mengikutinya secara live, dengan data rahasia disensor.
17. [Pulse](pulse.md): dashboard tentang apa yang sedang dikerjakan aplikasi (request, request dan query lambat, exception, queue dan job) dari semua worker isolate.
18. [Cache, event, queue, penjadwalan](background.md): cache dan lock, event, job dan batch di queue, tugas terjadwal.
19. [Horizon](horizon.md): worker queue di bawah supervisor yang menyesuaikan jumlahnya dengan beban, dan dashboard-nya.
20. [Mail dan notifikasi](mail.md): SMTP, mailable, serta notifikasi mail dan database.
21. [Broadcasting](broadcasting.md): Laravel Echo, protokol Pusher seperti Reverb, channel private dan presence.
22. [Excel dan CSV](excel.md): ekspor dan impor dengan concern Laravel Excel, di-stream dengan memori konstan, impor tervalidasi dengan nomor baris.
23. [PDF](pdf.md): tiga cara membuat PDF, serta cara menyajikan dan menyimpannya.
24. [Media library](medialibrary.md): file dan gambar yang dilekatkan ke model di tabel media Spatie, dengan konversi gambar murni Dart.
25. [Pembayaran](payments.md): Midtrans, Xendit, dan Stripe di balik satu API, dengan webhook yang diverifikasi dan diterapkan tepat sekali.
26. [LiveKit](livekit.md): kelas video dan rapat lewat WebRTC: access token, room dan participant, webhook yang terverifikasi.
27. [Google](google.md): Google Calendar user lewat OAuth dengan refresh, service account, event dengan tamu dan link Google Meet.
28. [Teobiefy](teobiefy.md): payload API terenkripsi yang kompatibel dengan protokol teobiefy v1 di Laravel (handshake X25519, ChaCha20-Poly1305).
29. [Redis](redis.md): cache, lock, rate limit, queue, dan broadcasting lintas server, saat satu server tidak cukup.
30. [S3](s3.md): facade `Storage` di S3, R2, MinIO, dan layanan lain yang kompatibel.
31. [Scout](scout.md): pencarian di tabel model itu sendiri, berdasarkan kata atau makna.
32. [String, helper, dan koleksi](helpers.md): `Str`, `retry`, `once`, `pluck`, ...
33. [Lokalisasi](localization.md): terjemahan, bentuk jamak, dan locale sebuah request.
34. [Feature flag](feature-flags.md): Laravel Pennant: fitur ditentukan sekali per scope dan disimpan.
35. [HTTP client](http-client.md): request keluar dengan `Http`, retry, dan `Http.fake()`.
36. [Server MCP](mcp.md): tool, resource, dan prompt yang ditawarkan aplikasi Anda ke client AI.
37. [Client Flutter](flutter-client.md): client bertipe yang dihasilkan dari route, dengan validasi di perangkat.
38. [Testing](testing.md): `TestClient`, helper database, fake, konformansi.
39. [Deployment](deployment.md): bundle native, Docker, Cloud Run, VPS (systemd + Caddy).
40. [Koeksistensi dengan Laravel](laravel-coexistence.md): kontrak kompatibilitas.
41. [Migrasi dari Laravel](migrating-from-laravel.md): pindahkan endpoint satu per satu di balik proxy.
42. [Upgrade](upgrading.md): yang perlu diubah saat pindah ke rilis minor baru.
43. [Rilis](releases.md): jalur rilis dan isi setiap versi.
44. [Keamanan](security.md): default yang aman dan suite keamanan.
45. [Performa](performance.md): harness benchmark.
46. [Operasional](operations.md): isolate, koneksi database, load shedding, metrik, dan shutdown di production.
47. [Benchmark](benchmarks.md): Daravel dibandingkan dengan Laravel Octane dan klasik, serta cara mereproduksinya.
48. [Tabel paritas Laravel ⇄ Daravel](../parity.md): setiap API Laravel dan bentuknya di Daravel (dihasilkan otomatis, dalam bahasa Inggris).

English: [Daravel documentation](../index.md).

Contoh kode di panduan ini disalin dari file yang dikompilasi dan diuji
(`packages/daravel/test/docs/guide_examples_test.dart`) oleh
`dart run tool/docs/generate.dart`, sehingga tidak bisa usang.
