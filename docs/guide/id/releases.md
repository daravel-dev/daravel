<!-- source: releases.md -->
<!-- sha256:ab5dd340313b -->
# Rilis dan versioning

Daravel `1.x` adalah lini rilis stabil. Paket-paketnya (didaftar
di awal
[changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md))
dirilis bersama dengan satu versi,
dipublikasikan di [pub.dev](https://pub.dev/packages/daravel) oleh publisher
terverifikasi `framework.daravel.dev`.

| Versi | Sorotan |
| :-- | :-- |
| `1.38.0` | Daravel 1.38.0. Sebuah request membutuhkan kerja 5 sampai 56 % lebih sedikit, server tetap menjawab saat diserbu request, job tidak gagal hanya karena basis data atau Redis hilang sebentar, `dartisan down` juga menahan worker dan scheduler, pengaturan yang tidak mungkin benar disebut saat server mulai, dan lebih dari 120 perbaikan, di antaranya perintah yang menghapus lebih dari seharusnya |
| `1.37.0` | Daravel 1.37.0. `dartisan profile` merinci waktu yang dipakai sebuah route, client yang berhenti membaca jawabannya diputus di Linux, `schema:diff` membandingkan key, index, dan foreign key, middleware berjalan dalam urutan Laravel, `migrate:rollback --step` menghitung migration, dan lebih dari 400 perbaikan di queue, database, migration, sesi, file, dan paket tambahan |
| `1.36.2` | Daravel 1.36.2. Variabel pada template resource MCP tidak memuat pemisah apa pun cara penulisannya, batch permintaan MCP tidak meninggalkan sisa, exists dan unique membandingkan angka dengan kolom teks sebagai teks di MySQL dan MariaDB, dua login bersamaan sama-sama tetap masuk ketika password mendapat hash baru, batas-batas satu limiter dengan kunci yang sama dihitung terpisah, dan Stripe menagih UGX serta lima mata uang berpecahan seribu dengan benar |
| `1.36.1` | Daravel 1.36.1. Rate limit menghitung berbagai ejaan satu key sebagai satu, dan user hanya ditemukan lewat ejaan itu, id berupa teks tidak pernah dibaca sebagai angka, password yang diganti saat seseorang login tetap berlaku, JWT tanpa jti bisa dicabut, role ditolak untuk model yang key-nya tidak muat di tabelnya, dan daravel_teobiefy mengenkripsi JSON apa pun cara penulisan tipenya |
| `1.36.0` | Daravel 1.36.0. Server satu proses berpindah ke rilis baru tanpa menolak request dan memberi tahu skrip deploy hasilnya, kolom terenkripsi seperti di Laravel, policy yang dapat menjawab 404, query model sebagai subquery, character set dan collation di migration, dan memori unggahan besar dikembalikan ke sistem |
| `1.35.0` | Daravel 1.35.0. Path, kolom, aturan validasi, dan jawaban makin sama dengan Laravel, database atau Redis yang hilang diketahui sesudah sekitar satu menit, db:transfer menyalin setiap nilai sampai digit terakhir, channel presence di beberapa server memperbaiki daftar anggota yang salah, dan MCP 2026-07-28 |
| `1.34.1` | Daravel 1.34.1. Nama yang panjang, potongan body yang sangat kecil, dan kunci yang bertabrakan tidak lagi membuat request lambat di luar proporsi ukurannya, decodeUntrustedJson untuk JSON yang di-decode aplikasi sendiri, aturan distinct dan in_array tetap cepat di samping aturan exclude, callback channel yang menjawab dengan Set atau Iterable kosong tidak menerima siapa pun, dan catatan tentang role milik user yang sudah dihapus menyebutkan apa yang ditemukan query-nya dan apa yang tidak |
| `1.34.0` | Daravel 1.34.0. DB.transaction yang dibatalkan oleh SQL-nya sendiri tidak lagi dianggap berhasil, setiap kali berhenti server menulis nasib setiap koneksi, penulisan biasa di PostgreSQL menyimpan rencananya, dan dart:io menerima koneksi baru sampai sekitar dua kali lebih cepat |
| `1.33.1` | Daravel 1.33.1. Server yang berhenti saat bebannya berat menjawab atau menolak semua yang sudah tersambung dan menepati batas waktunya, tidak ada handler yang mulai setelah servernya berakhir, dan transaksi bersarang di PostgreSQL yang savepoint-nya hilang kembali gagal seperti di 1.32 |
| `1.33.0` | Daravel 1.33.0. Pemakaian CPU yang lebih kecil untuk setiap request dan untuk database, client PostgreSQL milik Daravel sendiri, singleton yang menolak menyimpan apa yang menjadi milik satu request, 503 dengan Retry-After selama database mati, transaksi yang di-rollback saat query yang tidak ditunggunya gagal, UnknownCommitException, DB_REQUIRE_AUTH, DB_SOCKET untuk MySQL dan MariaDB, pembacaan singkat yang berbagi koneksi, presence channel yang memberi tahu siapa yang pergi saat sebuah server mati, core native eksperimental milik Daravel sendiri untuk DARAVEL_ENGINE=native, dan banyak perbaikan |
| `1.32.1` | Impor Excel yang barisnya hanya memakan sebanyak isi selnya sendiri, dengan batas untuk satu baris sheet atau CSV; beberapa server-sent event sekaligus sampai ke client yang penulisannya selesai terlambat, seperti di Windows; stop selama start yang lama berakhir dengan exit code 0; jawaban server S3 dibaca dalam waktu yang sebanding dengan panjangnya |
| `1.32.0` | Daravel 1.32.0. Session yang berakhir saat password diganti dan logoutOtherDevices, pembayaran yang dicatat sebelum gateway ditanya, DB.afterCommit, operator jsonb PostgreSQL di SQL mentah, relasi latestOfMany yang memuat satu baris di setiap query, validated() yang memberi apa yang disebut rule, migrasi yang tidak ikut dijalankan oleh rilis kedua, server APP_PROCESSES yang berhenti saat tidak satu pun prosesnya kembali mendengarkan, pemakaian CPU yang lebih kecil untuk setiap query di MySQL dan MariaDB, dan banyak perbaikan |
| `1.31.0` | Daravel 1.31.0. Update dan delete yang mematuhi limit, offset, dan join, policy dari make:policy yang menolak sampai aturannya ditulis, pengulangan request yang aman lewat Idempotency-Key, token dari Firebase, Google, dan penerbit lain, lock di sekitar migrate, HTTP_CANCEL_ON_TIMEOUT=enforce, circuit breaker untuk HTTP client, dartisan check dan api:breaking, ServiceProvider.shutdown, peringatan memori, alat uji gangguan, 503 saat Redis mati, mesin HTTP native eksperimental (daravel_native), dan rahasia yang disamarkan di lebih banyak bentuk URL |
| `1.30.0` | Daravel 1.30.0. Jumlah isolate HTTP mengikuti prosesor secara default (paling banyak 8) dengan cache yang dipakai bersama, pergantian server multi-proses yang sedang berjalan ke rilis baru, tamu dikirim ke halaman login, halaman error debug, limit eager load per parent, token ES256, route:explain, schema:diff, dan doctor --live, role per tim, pembacaan workbook .xls dan gaya sel di ekspor .xlsx, data Pulse semua server di satu database, TRUSTED_PROXIES, dan perbaikan keamanan untuk JWT yang sudah dicabut saat Redis mati, error key EdDSA, gambar yang lama dikonversi, log debug Pusher, dan login MySQL tanpa TLS |
| `1.30.0-rc.1` | Kandidat rilis 1.30.0. Jumlah isolate HTTP mengikuti prosesor secara default (paling banyak 8) dengan cache yang dipakai bersama, pergantian server multi-proses yang sedang berjalan ke rilis baru, tamu dikirim ke halaman login, halaman error debug, limit eager load per parent, token ES256, route:explain, schema:diff, dan doctor --live, role per tim, pembacaan workbook .xls dan gaya sel di ekspor .xlsx, data Pulse semua server di satu database, TRUSTED_PROXIES, dan perbaikan keamanan untuk error key EdDSA, gambar yang lama dikonversi, log debug Pusher, dan login MySQL tanpa TLS |
| `1.29.3` | Session yang berakhir saat sebuah request berjalan tetap berakhir; request dengan JWT dijawab 503 selama store denylist tidak bisa dibaca, begitu juga request yang membutuhkan user dari session yang tidak bisa dibaca; logout dengan store file sudah tersimpan di disk sebelum dijawab; perubahan permission sampai ke semua server, juga setelah cache dikosongkan |
| `1.29.2` | TrustProxiesMiddleware dengan trustAll mengambil klien dari hop terdekat ke peer; peer IPv4-mapped cocok dengan rentang IPv4 |
| `1.29.1` | Timer provider yang melempar error setelah boot tidak lagi mengakhiri worker; paket yang di-pin ke versi eksak tetap di-pin oleh dartisan upgrade; catatan panduan tentang queue yang diambil embedded queue worker dan mcp:serve di Windows |
| `1.29.0` | Daravel 1.29.0. Load shedding aktif secara default di produksi, stop yang menunggu request yang sedang berjalan dan menghentikan embedded worker dalam satu SHUTDOWN_TIMEOUT, batas handler per worker saat pool database sibuk, group middleware api dan web di route file-nya, mode maintenance di cache store bersama, W3C Trace Context, upload langsung ke S3 di media library, dan EdDSA lewat libcrypto di Linux |
| `1.29.0-rc.4` | Kandidat rilis keempat 1.29.0. Route web yang menjalankan middleware grup web sendiri kembali memilih per grup route, embedded worker berhenti dalam satu SHUTDOWN_TIMEOUT, sinyal stop saat start tidak menyisakan server yang melayani, dartisan upgrade mengatur semua paket Daravel dan menyebut apa yang perlu dicek |
| `1.29.0-rc.3` | Kandidat rilis ketiga 1.29.0. Tiap worker menentukan batas handler-nya sendiri selama handler-nya mengantre untuk pool database yang sibuk (HTTP_MAX_CONCURRENCY bernilai auto bila tidak diatur), /metrics menampilkan batas itu dan request yang mengantre, paginateJson mengembalikan satu halaman kolom sebagai JSON |
| `1.29.0-rc.2` | Kandidat rilis kedua 1.29.0. Graceful shutdown menunggu request yang sedang berjalan, batas header diterapkan dengan lebih dari satu isolate, HTTP_MAX_CONCURRENCY membatasi request yang ditangani satu worker sekaligus |
| `1.29.0-rc.1` | Kandidat rilis 1.29.0. Load shedding aktif secara default di produksi, group middleware web dan api di setiap route file-nya, mode maintenance di cache store bersama, W3C Trace Context, upload langsung ke S3 dan temporary URL di media library, client MySQL dan MariaDB disertakan di dalam daravel_mysql, response daravel_teobiefy terkompresi Zstandard, token EdDSA ditandatangani dan diverifikasi oleh libcrypto sistem di Linux, dan perbaikan keamanan untuk secret JWT HS256 yang seluruhnya byte nol |
| `1.28.2` | Perbaikan keamanan: media library menolak file yang nama dan isinya tidak sepakat sebagai halaman atau XML, misalnya gambar bernama .html |
| `1.28.1` | Start dengan beberapa isolate yang gagal sebagian kini menghentikan worker yang sudah berjalan; dartisan new menulis proyek yang lolos langkah format CI-nya sendiri dan menyimpan pustaka SQLite CI; client:flutter memvalidasi field file sebagai file |
| `1.28.0` | Kolom, relasi, form request, dan token middleware bertipe, semua rule validasi Laravel 13, Dart 3.14 atau lebih baru, paket baru daravel_horizon, daravel_reverb, daravel_reverb_client, daravel_mcp, dan daravel_lints_plugin, serta perbaikan keamanan untuk TLS database, SQL berisi beberapa statement, JWT tanpa exp, konversi gambar, key rate limit, dan daftar perintah yang diizinkan untuk run_command MCP di produksi |
| `1.27.15` | Lock Redis yang SET-nya belum dijalankan server yang macet saat timeout perintah tiba tidak lagi dibiarkan terpegang; dartisan menulis import sebuah registry seperti tata letak dart format dan, di dalam region import, dalam urutan directives_ordering |
| `1.27.14` | Client yang putus di tengah body, angka tanpa nilai integer, dan byte bukan UTF-8 tidak lagi menjadi error server |
| `1.27.13` | Cast tanggal menulis string tanggal dalam format kolom; QueryException tetap membawa stack trace saat driver tidak memberinya |
| `1.27.12` | Perbaikan: setiap guard menyimpan token yang dipakainya mengautentikasi request dan hanya menjawab dari token itu, juga pada request yang diautentikasi guard lain; guard yang diberi user lain melupakan token user sebelumnya; peringatan untuk guard yang didaftarkan dengan nama lain atau dengan nama yang sudah dipakai |
| `1.27.11` | Perbaikan: withoutMiddleware hanya melepas entri yang disebutnya, alias berparameter tidak lagi membawa serta semua middleware sekelasnya; peringatan, saat pool dibuka dan di dartisan doctor, untuk session MySQL atau MariaDB yang mengikuti server dan bukan UTC |
| `1.27.10` | Perbaikan: global scope model dan batasan soft delete berlaku untuk query yang kondisinya memakai OR, dikelompokkan seperti callScope Laravel; trash flag berlaku untuk seluruh query; chunkById dan cursorPaginate mengelompokkan kondisi OR sebelum batasnya |
| `1.27.9` | Perbaikan: server HTTP tetap melayani saat respons tidak dapat ditulis utuh atau galat tidak sampai ke request mana pun, dan mencatat serta menghitung keduanya; hanya baris request yang persis berbunyi HEAD yang menjadi request HEAD |
| `1.27.8` | Perbaikan: BodyLimitsMiddleware hanya menurunkan HTTP_MAX_BODY dan bodyLimit rute yang memutuskan; distinct:strict dan distinct:ignore_case dibaca dan membandingkan seperti Laravel; tiap tugas terjadwal berjalan di scope sendiri; job gagal dicari lewat uuid tanpa mencocokkan kolom id; timer queue delay berhenti saat server menganggur |
| `1.27.7` | Perbaikan: validated() mempertahankan bentuk masukan, indeks list kanonik dan key kosong di validator; distinct membandingkan semua yang cocok dengan polanya; ability token gagal tertutup dan JWT diverifikasi sebelum dicabut; kegagalan membuka koneksi database sampai ke setiap request yang menunggu; log menyamarkan setiap map dan iterable, galat readiness tidak masuk body; jumlah variabel query dan form dibatasi |
| `1.27.6` | Perbaikan: referensi sel xlsx dibatasi sampai XFD dan ditulis di kolomnya; notifikasi Midtrans dikonfirmasi lewat API status, jumlah dan mata uang dibandingkan, pengenal dibatasi; upgrade WebSocket yang ditolak dijawab lewat siklus respons biasa; method override form membaca badan hanya bila ada route yang cocok |
| `1.27.5` | Perbaikan keamanan: pesan WebSocket dibatasi sebagai satu kesatuan dan bingkai kontrol dibatasi lajunya per koneksi; Encrypter memeriksa tipe kolom payload; RedisEventStream membaca Last-Event-ID dengan aman; mass assignment mencocokkan kolom guarded seperti Laravel |
| `1.27.4` | Perbaikan keamanan: mail Markdown dan alamat mail dibaca dalam satu lintasan; aturan validasi numerik dalam waktu linear |
| `1.27.3` | Perbaikan keamanan: URL permintaan dari baris permintaan, Host yang sah dan listener; header terusan hanya dari proxy tepercaya; garis miring dan token bearer dibaca dalam satu lintasan; host paling panjang 253 karakter |
| `1.27.2` | Perbaikan keamanan: nama channel broadcast dan pola channel berwaktu linear, distinct berwaktu linear; sum dan avg di PostgreSQL dan MySQL; publish berurutan |
| `1.27.1` | Perbaikan keamanan: pencocokan waktu linear untuk header part multipart, aturan validasi numerik, dan pola origin WebSocket; shutdown sesudah hashing password |
| `1.27.0` | Buffer, series, dan antrean yang dibatasi untuk beban production, hitungan attempt queue setia Laravel dengan pembatalan, transaksi SQLite IMMEDIATE dan retry busy, batas koneksi Pusher, SqlIdentifier, typed id, dan build lintas OS |
| `1.26.0` | File statis dengan URL berversi, driver session redis dan cache, CSP dengan nonce, TestClient bergaya browser, helper html.dart yang seragam dengan htmx, rate limit fail-closed, timeout transaksi, pesan coordinator bertipe dan payload isolate |
| `1.25.0` | JWT yang dipakai bersama tymon/jwt-auth, proxy strangler yang meneruskan form, upload, dan Host klien apa adanya, shadow parity per byte, interop Sanctum dan JWT diuji di Laravel 8 sampai 13, pemeriksaan JS inline dan SRI |
| `1.24.1` | Seluruh API publik terdokumentasi, padanan Laravel di panduan, aplikasi contoh dengan panduan setup |
| `1.24.0` | Scout dengan engine database serta pencarian semantic dan hybrid, ambang drift Pulse, contoh WebSocket |
| `1.23.1` | Perbaikan: nilai cache tulisan Laravel di tabel bersama dibaca sebagai miss, bukan error |
| `1.23.0` | Resource JSON:API yang dicek terhadap Laravel 13, `Concurrency`, `Process`, kolom vector di PostgreSQL dan MariaDB, job debounce, eager loading otomatis, shadow parity, dan `LegacyKey` untuk migrasi |
| `1.22.0` | Form dan file, 22 aturan validasi, route model binding, subdomain, kolom JSON, deteksi N+1 di Pulse |
| `1.21.1` | Exception melewati middleware, kolom insert, cast integer, lock overlap |
| `1.21.0` | Session guard, binding setelah auth, relasi snake_case, schema dan view PostgreSQL, Cast.decimalString, rule accepted dan declined |
| `1.20.1` | Session JSON Laravel 13 tetap utuh, test:e2e --serve tidak menyentuh database proyek, adopt untuk Laravel 8 sampai 13 |
| `1.20.0` | Logo baru, JSON PHP sekali jalan, streamJson, ukuran pool di doctor untuk MySQL/MariaDB |
| `1.19.1` | Roll-over replikasi menunggu write lock yang sibuk |
| `1.19.0` | date_format, session terenkripsi dan partitioned (database sebagai default), opsi JSON PHP untuk teobiefy dan phpCompatible |
| `1.18.1` | Body error pretty-print seperti Laravel, validator berhenti setelah aturan required gagal |
| `1.18.0` | Session, cookie terenkripsi, dan CSRF (daravel_session), COMPAT_LARAVEL_VERSION untuk Laravel 8 sampai 13, Crypt dengan PHP serialize(), APP_PROCESSES untuk server multi-proses, driver MySQL dua kali lebih cepat |
| `1.17.0` | Dashboard Pulse (daravel_pulse), `dartisan test:stress`, suite end-to-end Playwright (`e2e:install`, `test:e2e`) |
| `1.16.0` | Media library (daravel_medialibrary), `dartisan security:audit`, `coordinator:stats --url`, image Docker distroless, aplikasi contoh, dan pub points penuh untuk setiap paket |
| `1.15.0` | Excel dan CSV (daravel_excel), log viewer (daravel_log_viewer), `dartisan pub:add` untuk memasang paket, dan perbaikan command yang tidak pernah selesai dengan `withPermissions()` |
| `1.14.0` | Activity log (daravel_activitylog) dan penyimpanan S3 (daravel_s3), batas HTTP (body, idle, frame WebSocket), timeout database, serta penguatan menyeluruh pada queue, scheduler, storage, dan paket-paket |
| `1.13.0` | LiveKit (daravel_livekit) dan Google (daravel_google), load shedding (HTTP_MAX_IN_FLIGHT, HTTP_MAX_QUEUE_DELAY), catatan doctor, panduan operasional, metrik berlabel worker, perbaikan event presence lintas server |
| `1.12.0` | Redis dan Valkey (daravel_redis), role dan permission (daravel_permission), query filter (daravel_teorion), cache tags, eager loading kolom tertentu, exception unique violation bertipe, dan createOrFirst |
| `1.11.0` | Broadcasting lintas server (REVERB_SCALING_ENABLED), channel cache dan terenkripsi, 10k koneksi, rate limit satu statement, worker queue yang bisa dibangunkan |
| `1.10.1` | Perbaikan keamanan: pencabutan JWT di semua isolate, queue:restart dan queue:pause lintas proses, lock unique job |
| `1.10.0` | Broadcasting untuk Laravel Echo (protokol Pusher seperti Reverb; `ShouldBroadcast`, `BROADCAST_CONNECTION`), bcrypt C di Linux |
| `1.9.0` | Mail dan notifikasi (queue, tema markdown, channel broadcast), `Broadcast` lintas isolate, `DB_URL`, `dartisan upgrade`, panduan Bahasa Indonesia, benchmark dibanding Laravel |
| `1.8.1` | Perbaikan: adapter `client:flutter --state` tanpa paginator atau upload lolos `dart analyze --fatal-infos` |
| `1.8.0` | Paket driver, `db:install`, `db:transfer`, `withDatabaseConnection`; `client:flutter --state`/`--watch`; transaksi per koneksi |
| `1.7.0` | `dartisan client:flutter`: client Dart/Flutter bertipe dengan rule validasi server di perangkat |
| `1.6.0` | Server-sent events (`Response.sse`, frame `eventStream` Laravel) dan route WebSocket (`router.ws`) |
| `1.5.1` | Perbaikan: angka JSON di luar rentang double (`1e309`) menjadi 400, bukan 500 atau Infinity yang tersimpan |
| `1.5.0` | `daragic:export` (DAM), `TestTransport.socket`, `TouchableCacheStore.touch`; perbaikan rate limit bersama saat konkurensi |
| `1.4.1` | Perbaikan: header keamanan tidak lagi menumpuk antar-request di server yang berjalan |
| `1.4.0` | Referensi langsung `/docs/api`, lokalisasi (`trans`, `transChoice`, aturan plural 280 locale), `cache.headers` dan gzip, feature flag yang kompatibel dengan Pennant, `db:backup`; perbaikan respons `HEAD` |
| `1.3.0` | Registry model dan `model:show`, `mcp:serve` `models`/`db_query`/`read_logs`/`last_error`, `mcp:install`, `SCHEDULE_TIMEZONE`, lint `invalid_timezone`, image Docker tanpa SQLite; perbaikan `timezone('UTC')` |
| `1.2.0` | Binding DI dan `inject()`, helper string/tanggal/angka yang fluent, perhitungan kalender ala Carbon, shortcut query tanggal, `DB.whenQueryingForLongerThan`, `Context`, builder HTML bertipe, zona IANA di scheduler, `build --no-sqlite`, `mcp:serve` |
| `1.1.0` | Relasi polimorfik, `whereHas` bersarang, agregat relasi, input query sinkron, rule berantai, dua lint baru, near cache dan rate limit bersama; perbaikan transaksi konkuren, counter cache database, dan subquery PostgreSQL |
| `1.0.0` | Rilis stabil pertama: upload file, MySQL dan MariaDB (`daravel_mysql`), client `Http`, mode maintenance, `db:show`/`db:table`/`tinker` |
| `1.0.0-beta.3` | Metadata route (`.validates()`, `.returns()`) dan schema OpenAPI, input request bertipe, `.env.encrypted`, `dartisan adopt`, queue dan scheduler tertanam, jalur request yang lebih cepat |
| `1.0.0-beta.2` | Delegasi `dartisan`, halaman welcome, pengaman queue Laravel, fallback `PORT` |
| `1.0.0-beta.1` | Rilis publik pertama: framework Tier 1 lengkap |

Catatan lengkapnya ada di
[changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md)
dan di halaman [rilis GitHub](https://github.com/daravel-dev/daravel/releases).

## Versioning
<!-- sha256:aa132558cdde -->

- Daravel tetap di `1.x`; tidak ada rencana `2.0`. Rilis patch (`1.29.1`)
  hanya memperbaiki bug dan tidak pernah merusak kode yang ada. Perubahan
  yang merusak API Dart hanya dirilis di rilis minor (`1.30.0`), tidak
  pernah di patch, dan disertai catatan `Breaking:` di bawah "Upgrading can
  change what an application sees" pada entri changelog rilis itu,
  `dart fix` (`fix_data.yaml`) bila perubahannya mekanis, serta deprecation
  paling sedikit satu rilis minor lebih dulu bila API lama murah untuk
  dipertahankan. Aplikasi yang baru mengambil rilis minor setelah membaca
  catatannya dapat memakai `>=1.29.0 <1.30.0` alih-alih `^1.29.0`.
- Format yang berhadapan dengan Laravel (JSON error dan paginasi, token
  Sanctum, hash bcrypt, payload `Crypt`, tabel bersama) dikunci suite
  konformansi. Format itu hanya berubah agar lebih sesuai dengan Laravel, dan
  changelog menyebutkannya.
- Perbaikan keamanan dirilis untuk lini `1.x`; beta `1.0.0` tidak lagi
  didukung.
- Rilis minor dapat menambah nama ke `package:daravel/daravel.dart`. Bila
  aplikasi mendeklarasikan class dengan nama yang sama, Dart melaporkannya
  sebagai nama yang di-import dari dua tempat di setiap file yang meng-import
  keduanya. Karena itu, nama baru yang bisa bentrok dicantumkan di bawah
  "Upgrading can change what an application sees" pada entri changelog rilis
  tersebut. Pakai class dari framework, atau sembunyikan nama itu di import:

  ```dart
  // 1.23.0 mengekspor LegacyKey; aplikasi ini mempertahankan miliknya sendiri.
  import 'package:daravel/daravel.dart' hide LegacyKey;
  import 'package:my_app/app/support/legacy_key.dart';
  ```

## Branch
<!-- sha256:e154970e2a35 -->

Seperti Laravel, Daravel menyimpan satu branch per versi mayor. `main` adalah
tempat pengembangan; `1.x` mengikuti rilis `1.x` terbaru. Dokumentasi ini
tersedia untuk keduanya: `1.x` adalah default, `main` menjelaskan pekerjaan
yang belum dirilis.
