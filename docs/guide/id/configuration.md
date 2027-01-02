<!-- source: configuration.md -->
<!-- sha256:463a8fcb3ab3 -->
# Konfigurasi

## File environment
<!-- sha256:dfa7777756f0 -->

Konfigurasi berasal dari environment, dibaca dengan urutan ini (yang
belakangan menang):

1. `.env` di root proyek;
2. `.env.{APP_ENV}` (misalnya `.env.testing`), bila `APP_ENV` di-set;
3. environment proses;
4. override yang diberikan di kode (`withEnv({...})`, dipakai oleh test).

Sintaksnya sama dengan Laravel (phpdotenv 5): komentar, `export`, kutip
tunggal dan ganda, escape di dalam kutip ganda, nilai berkutip ganda yang
membentang beberapa baris, dan referensi `${NAME}`. `$NAME` tanpa kurung
kurawal tetap seperti yang ditulis, jadi password seperti `p$ss` terbaca
sama di Laravel dan Daravel.

Beri tanda kutip pada nilai yang berisi `#`. Tanpa kutip, Laravel mengakhiri
nilai di `#` mana pun (`ab#cd` menjadi `ab`), sedangkan Daravel hanya di `#`
yang didahului spasi atau tab, jadi keduanya membaca nilai yang berbeda.
`dartisan doctor` menyebutkan key seperti itu, bukan nilainya (sejak 1.35.0).

Nama tanpa nilai (`APP_ENV=`, `CACHE_PATH=`) berarti nilai bawaan bila tidak
ada arti lain yang mungkin: `APP_ENV` (`production`), direktori, tabel, host,
path dashboard, serta nama disk, guard, atau queue. `null` di sana dibaca
sama. `CACHE_PREFIX=`, `REDIS_PREFIX=` dan `SESSION_SAME_SITE=` memang berarti
tidak ada. Di environment proses, tanda kutip yang mengapit seluruh nilai
dibuang, seperti di Laravel: `docker run --env-file` meneruskan tanda kutip
dari file-nya.

`dartisan key:generate` menulis `APP_KEY` baru. Tanpa `.env`, `APP_ENV`
default-nya `production`. Dengan `APP_ENV=production`, server (`serve`,
`bin/server`) tidak mau start tanpa `APP_KEY`; perintah yang boot tanpa
melayani request, seperti `migrate`, `db:seed` atau `doctor`, tetap
berjalan dan mencatat peringatan, dan `key:generate` tidak pernah
mem-boot aplikasi.

`APP_KEY` yang berisi satu byte diulang 32 kali (`base64:AAAA...A=`) adalah
placeholder, bukan rahasia: aplikasi tidak mau boot dengannya di environment
mana pun, kecuali dengan `APP_ENV=testing`, yang hanya mencatat peringatan.
Di `APP_PREVIOUS_KEYS`, kunci seperti itu mencatat peringatan dan tetap
mendekripsi, jadi salin dulu ke sana bila ada data tersimpan yang dienkripsi
dengannya; setelah itu `dartisan key:generate --force` menggantinya.

## File environment terenkripsi
<!-- sha256:be901498c420 -->

`dartisan env:encrypt` menulis `.env.encrypted` dalam format
`php artisan env:encrypt`; set `DARAVEL_ENV_ENCRYPTION_KEY` (atau
`LARAVEL_ENV_ENCRYPTION_KEY`) dan aplikasi mendekripsinya di memori saat
boot. Lihat [Deployment](deployment.md#secret-file-environment-terenkripsi).

## Konfigurasi bertipe
<!-- sha256:9d364dd5d9b0 -->

Setiap modul membaca variabelnya ke dalam section bertipe (`AppConfig`,
`DatabaseConfig`, `CacheConfig`, `QueueConfig`, ...), yang divalidasi saat
boot: mode debug di produksi, `APP_KEY` yang rusak, atau `DB_CONNECTION`
yang tidak dikenal menghentikan aplikasi dengan pesan yang jelas.

<!-- include: packages/daravel/test/docs/foundation_examples_test.dart#config-read -->
```dart
final app = Config.section<AppConfig>(); // typed
final name = Config.get<String>('app.name'); // dot notation, like config()
final key = Config.get<String>('app.key'); // APP_KEY, as config('app.key')
```
<!-- /include -->

`app.key` dan `app.previous_keys` adalah `APP_KEY` dan
`APP_PREVIOUS_KEYS`, seperti di `config/app.php` Laravel; versi bertipenya
`AppConfig.appKey` dan `AppConfig.previousKeys` (`AppConfig.key` adalah
nama section-nya, `app`, seperti di setiap section). `AppConfig.toString()`
tidak menampilkan kedua key itu, tetapi `Config.get('app')` dan
`AppConfig.toMap()` memuat keduanya apa adanya, seperti `config('app')`:
jangan mencatat, mengembalikan, atau menserialisasinya. Redaksi log
(`LOG_REDACT`) bekerja menurut nama field, bukan path-nya, jadi tidak
menangkap `key` di sana. `APP_KEY` yang tidak di-set terbaca sebagai
string kosong: kode yang menandatangani dengannya sebaiknya menolak key
kosong.

`Config.get` mengembalikan fallback untuk key yang tidak didefinisikan
section mana pun, seperti `config()`. Karena itu menyembunyikan pengaturan
yang tidak dibaca apa pun (`app.demo_password` tanpa `DEMO_PASSWORD` di
baliknya), aplikasi mencatat satu peringatan per key seperti itu, bertitik
atau tidak, saat pertama kali tiap isolate membacanya:
`Config: [app.demo_password] is defined by no configuration section`. Key
yang didefinisikan section, atau diberi nilai dengan
`ConfigRepository.set`, tidak pernah dilaporkan, walaupun nilainya `null`,
begitu pula `Config.has`. Paling banyak 256 key yang hilang dilacak;
peringatan untuk key tak terdefinisi pertama sesudahnya menyebutkan hal
itu, dan tidak ada peringatan lain sesudahnya. Baca variabel environment
Anda sendiri dengan `env('DEMO_PASSWORD')`, atau beri section seperti di
bawah.

Pengaturan Anda sendiri juga mendapat section:

<!-- include: packages/daravel/test/docs/foundation_examples_test.dart#config-section -->
```dart
final class BillingConfig implements ConfigSection {
  BillingConfig(this.currency, this.trialDays);

  factory BillingConfig.fromEnv(Env env) => BillingConfig(
    env.string('BILLING_CURRENCY', 'IDR'),
    env.integer('BILLING_TRIAL_DAYS', 14),
  );

  final String currency;
  final int trialDays;

  @override
  String get key => 'billing';

  @override
  Map<String, Object?> toMap() => {
    'currency': currency,
    'trial_days': trialDays,
  };
}
```
<!-- /include -->

Daftarkan di `bootstrap/app.dart`, lalu baca dengan
`Config.section<BillingConfig>()`:

<!-- include: packages/daravel/test/docs/foundation_examples_test.dart#config-register -->
```dart
.withConfig(BillingConfig.fromEnv)
```
<!-- /include -->

`Env` punya pembaca bertipe: `string`, `integer`, `boolean`, `duration`
(`30s`, `5m`, `500ms`), `list`, `url`, dan `enumValue`. Konfigurasi dibekukan
setelah boot.

## Variabel umum
<!-- sha256:510e7e15eac2 -->

| Variabel | Default | Kegunaan |
| :-- | :-- | :-- |
| `APP_ENV`, `APP_DEBUG` | `production`, `false` | Environment dan output debug |
| `APP_KEY`, `APP_PREVIOUS_KEYS` | tidak ada | `APP_KEY` mengenkripsi (`Crypt`, cookie) dan menandatangani (signed URL, JWT HS256 tanpa `JWT_SECRET`); setelah rotasi, kunci di `APP_PREVIOUS_KEYS` (dipisah koma) tetap mendekripsi cookie dan payload `Crypt` serta memverifikasi signed URL dan token upload `daravel_medialibrary`, tetapi tidak pernah mengenkripsi atau menandatangani. JWT membaca `JWT_PREVIOUS_SECRETS` sebagai gantinya |
| `APP_CIPHER` | `AES-256-CBC` | Cipher `Crypt` (seperti Laravel) |
| `SIGNED_URL_DECODED_KEY` | `false` | `true` menandatangani URL baru dengan kunci hasil decode, seperti 1.28 dan sebelumnya ([Routing](routing.md#signed-url)) |
| `JWT_SECRET`, `JWT_PREVIOUS_SECRETS` | `APP_KEY`, tidak ada | Secret HS256 guard JWT (minimal 32 byte, minimal 16 di antaranya tersisa setelah byte nol di ujungnya dibuang), dan secret dari sebelum rotasinya atau rotasi `APP_KEY` (dipisah koma), yang memverifikasi tetapi tidak pernah menandatangani ([Autentikasi](auth.md#merotasi-secret-hs256)) |
| `APP_HOST`, `APP_PORT`, `PORT` | `127.0.0.1`, `8000` | Alamat server; `PORT` dari platform container dipakai bila `APP_PORT` tidak diisi, dan host-nya lalu `0.0.0.0` kecuali `APP_HOST` diisi lain |
| `APP_ISOLATES` | `auto` | Worker isolate HTTP; `auto` (atau `auto:MAX`), juga bila tidak diisi, untuk satu per prosesor yang boleh dipakai, ditahan oleh memori, VM, SQLite, dan state yang disimpan di setiap isolate (`CACHE_STORE=memory`, `QUEUE_CONNECTION=memory`, `PENNANT_STORE=array`, `SESSION_DRIVER=array`); angka menetapkannya, `1` untuk satu ([Operasional](operations.md#isolate)) |
| `APP_PROCESSES` | `1` | Proses server di port berurutan di belakang proxy ([Deployment](deployment.md#beberapa-proses)); butuh penyimpanan bersama atau `APP_PROCESSES_ALLOW_UNSHARED_STATE` |
| `APP_MAINTENANCE_DRIVER`, `APP_MAINTENANCE_STORE` | `file`, `CACHE_STORE` | Tempat `dartisan down` menyimpan mode maintenance: `file` (`storage/framework/down`) atau `cache`, cache store `APP_MAINTENANCE_STORE` yang dipakai bersama oleh beberapa server ([Deployment](deployment.md#beberapa-server)); bila tidak diisi atau kosong, store-nya `CACHE_STORE` (skeleton Laravel memakai `database`). Driver lain, atau store yang tidak dikenal dengan `cache`, menggagalkan boot |
| `APP_CLUSTERED` | tidak diset | Beberapa instance aplikasi melayani bersama (replika di belakang load balancer). `true`: server tidak mau start selama `CACHE_STORE`, `CACHE_LIMITER`, atau `QUEUE_UNIQUE_LOCK_STORE` menunjuk ke penyimpanan yang tidak dipakai bersama oleh semua instance: `memory`, `array`, `process`, `file`, atau buatan sendiri yang scope-nya bukan `StateScope.cluster` (`CACHE_LIMITER=process` selalu berarti penyimpanan bawaan, dan `CACHE_STORE=array` penyimpanan `memory`); tidak diset: server production dengan penyimpanan seperti itu mencatat satu peringatan; `false`: tanpa pemeriksaan (tambahan Daravel; [Deployment](deployment.md#beberapa-replika)) |
| `APP_PROCESSES_ALLOW_UNSHARED_STATE` | `false` | `true` menerima state milik sendiri di setiap proses atau instance, di bawah `APP_PROCESSES` dan `APP_CLUSTERED`, dan membungkam peringatannya |
| `FILESYSTEM_SHARED_DISKS` | tidak diset | Disk lokal yang direktorinya di-mount setiap instance (nama dipisah koma), dikecualikan dari peringatan tentang disk di satu mesin di bawah `APP_CLUSTERED` (tambahan Daravel; [Deployment](deployment.md#beberapa-replika)) |
| `SESSION_DRIVER`, `SESSION_LIFETIME`, `SESSION_COOKIE` | `database`, `120`, `<app>_session` | Tempat session disimpan (`database` memerlukan tabel `sessions`), cookie terenkripsi, dan CSRF, dengan `daravel_session` ([Session](sessions.md)) |
| `COMPAT_LARAVEL_VERSION` | `12` | Versi mayor Laravel (8 sampai 13) yang body error dan validasinya dipakai aplikasi ([Koeksistensi dengan Laravel](laravel-coexistence.md#versi-laravel-yang-lebih-lama)) |
| `DB_CONNECTION`, `DB_HOST`, `DB_PORT`, `DB_DATABASE`, `DB_USERNAME`, `DB_PASSWORD` | `sqlite` | `sqlite`, `pgsql`, `mysql`, atau `mariadb` (path di `DB_HOST` berarti Unix socket PostgreSQL) |
| `DB_SOCKET` | | File Unix socket milik server MySQL atau MariaDB di mesin ini, seperti di Laravel; mengalahkan `DB_HOST` ([Database](database.md#database-di-mesin-yang-sama)) |
| `DB_URL` | | Satu URL sebagai pengganti key di atas, seperti di Laravel 12: `postgres://user:pass@host:5432/app?sslmode=require`. Bagian-bagiannya menggantikan nilai `DB_*` yang sesuai; yang tidak disebut tetap ([Database](database.md#url-database)) |
| `MAIL_MAILER` | `log` (`array` di test) | `smtp`, `log`, `array`, atau transport yang didaftarkan ([Mail](mail.md)) |
| `MAIL_SCHEME`, `MAIL_HOST`, `MAIL_PORT`, `MAIL_USERNAME`, `MAIL_PASSWORD` | `smtp`, `127.0.0.1`, `2525` | Server SMTP; `smtps` (atau port 465) untuk TLS sejak awal |
| `MAIL_FROM_ADDRESS`, `MAIL_FROM_NAME` | `hello@example.com`, `APP_NAME` | Pengirim default |
| `BROADCAST_CONNECTION` | `daravel` | Tujuan event broadcast: `daravel` (server ini), `reverb`, `pusher`, `log`, `null` ([Broadcasting](broadcasting.md)) |
| `REVERB_APP_ID`, `REVERB_APP_KEY`, `REVERB_APP_SECRET` | tidak ada | Aplikasi Pusher yang dipakai server ini untuk melayani Echo (atau Reverb tujuan pengiriman) |
| `REVERB_HOST`, `REVERB_PORT`, `REVERB_SCHEME` | tidak ada, 443, `https` | Reverb tujuan `BROADCAST_CONNECTION=reverb` |
| `REVERB_SCALING_ENABLED`, `REVERB_SCALING_CONNECTION` | `false`, koneksi default | Beberapa server berbagi broadcasting melalui database ([Broadcasting](broadcasting.md#beberapa-server)) |
| `REVERB_SCALING_DRIVER` | `database` | Sarana berbagi antarserver: `database`, atau `redis` dengan [daravel_redis](redis.md) |
| `REVERB_SCALING_POLL`, `REVERB_SERVER_ID` | `100ms`, nama host dan id proses | Seberapa sering server membaca event server lain tanpa `NOTIFY` (PostgreSQL memilikinya), dan nama server ini |
| `REVERB_SCALING_RECONCILE` | `30s` | Seberapa sering setiap server membandingkan anggota channel presence-nya dengan apa yang sudah diberitahukannya kepada client, lalu mengirim yang belum mereka terima; `0` untuk tidak pernah ([Broadcasting](broadcasting.md#beberapa-server)) |
| `REVERB_ENCRYPTION_MASTER_KEY_BASE64` | tidak ada | 32 byte dalam base64 untuk mengenkripsi channel `private-encrypted-` (`PUSHER_ENCRYPTION_MASTER_KEY_BASE64` dengan `pusher`) |
| `DB_CHARSET`, `DB_COLLATION`, `DB_TIMEZONE` | `utf8mb4`, `utf8mb4_unicode_ci`, `+00:00` | MySQL dan MariaDB, sebagaimana dibaca Laravel, tetapi koneksinya selalu memakai `utf8mb4`, apa pun isi `DB_CHARSET`. Zona waktu session adalah UTC sejak 1.28.0; set untuk memakai zona lain, misalnya `SYSTEM` untuk zona host server (lihat [Database](database.md#zona-waktu-session)) |
| `DB_STRICT`, `DB_SQL_MODES`, `DB_ISOLATION_LEVEL` | dari server | Pengaturan session MySQL dan MariaDB, seperti `'strict'`, `'modes'`, dan `'isolation_level'` di Laravel ([Database](database.md)) |
| `DB_INIT_COMMANDS` | tidak ada | Statement yang dipisahkan `;` yang dijalankan setiap koneksi MySQL atau MariaDB baru setelah pengaturan session, seperti `PDO::MYSQL_ATTR_INIT_COMMAND` di Laravel (`init_commands` di options koneksi atau `DB_URL`) ([Database](database.md)) |
| `DB_POOL_SIZE`, `DB_SSLMODE` | `10`, tanpa TLS | Pool koneksi per isolate (kosong dengan `APP_ISOLATES` auto atau tidak diisi, atau `auto`: disesuaikan untuk isolate, [Operasional](operations.md#koneksi-database)); TLS: `disable`, `require` (terenkripsi, tidak diperiksa), `verify-full` ([Database](database.md#tls-ke-server-database)) |
| `DB_SSLROOTCERT` (MySQL juga `MYSQL_ATTR_SSL_CA`) | | Berkas CA yang menandatangani sertifikat server database. Bila diisi tanpa `DB_SSLMODE`, artinya `verify-full`; dengan `DB_SSLMODE=disable` koneksinya tetap tanpa TLS |
| `DB_MYSQL_SERVER_PUBLIC_KEY`, `DB_MYSQL_PUBLIC_KEY_RETRIEVAL` | tidak ada, tidak diisi | MySQL tanpa TLS: berkas PEM berisi RSA public key server untuk `caching_sha2_password`, seperti `MYSQL_ATTR_SERVER_PUBLIC_KEY` di PDO, dan apakah key boleh diminta dari server sebagai gantinya (`false` tidak pernah; tidak diisi: kecuali ada key yang di-pin) ([Database](database.md#mysql-tanpa-tls-public-key-server)) |
| `DB_SEARCH_PATH` (atau `DB_SCHEMA`) | dari server | Schema PostgreSQL pada setiap koneksi (`billing, hr, public`), `'search_path'` dari Laravel |
| `DB_CONNECT_TIMEOUT`, `DB_QUERY_TIMEOUT` | `10`, `30` | Detik yang boleh dipakai koneksi PostgreSQL atau MySQL untuk terbuka, dan sebuah statement untuk berjalan (`0` untuk tanpa batas; statement yang macet akan menahan koneksi pool-nya selamanya) |
| `DB_MIGRATION_LOCK_TIMEOUT` | `60` | Berapa detik `migrate` dan command migrasi lain menunggu selama proses lain memigrasi database yang sama (`0` untuk langsung gagal, `off` untuk tanpa lock) ([Database](database.md#migrasi)) |
| `DB_STATEMENT_CACHE_SIZE` | `32`, PostgreSQL `100` | Prepared statement yang disimpan setiap koneksi pool. Di MySQL dan MariaDB setiap koneksi dari setiap proses berbagi `max_prepared_stmt_count` milik server (default 16.382) ([Database](database.md#prepared-statement-di-mysql-dan-mariadb)); di PostgreSQL `0` berarti tidak menyimpan apa pun ([Database](database.md#client-postgresql)) |
| `DB_PGSQL_SHARED_READS` | `0`, dengan `DARAVEL_ENGINE=native` `8` | PostgreSQL: berapa query baca pendek yang boleh memakai satu koneksi sekaligus saat semua koneksi terpakai. `0` berarti tidak ada yang berbagi ([Database](database.md#query-baca-pendek-yang-berbagi-koneksi)) |
| `DB_MYSQL_SHARED_READS` | `0`, dengan `DARAVEL_ENGINE=native` `8` | MySQL dan MariaDB: berapa query baca pendek yang sedang menunggu koneksi boleh dikirim dalam satu write. Tidak di belakang ProxySQL, MaxScale, atau di Aurora ([Database](database.md#query-baca-pendek-dalam-satu-write-di-mysql-dan-mariadb)) |
| `DB_PGSQL_CLIENT` | `daravel` | Kode yang mengirim query ke PostgreSQL: milik Daravel sendiri, atau `package` untuk `package:postgres` ([Database](database.md#client-postgresql)) |
| `DB_REQUIRE_AUTH` | semua, clear text hanya lewat TLS atau di mesin ini | PostgreSQL: cara login yang boleh diminta server (`scram-sha-256`, `md5`, `password`, `none`), dipisahkan koma ([Database](database.md#cara-postgresql-boleh-meminta-password)) |
| `DB_IDLE_TRANSACTION_TIMEOUT` | tidak ada | Detik sebuah session PostgreSQL atau MariaDB boleh menganggur di dalam transaksi sebelum server mengakhirinya dan melakukan rollback (`0` untuk tidak ada; MySQL tidak punya pengaturan ini) ([Database](database.md#transaksi-yang-tertinggal-terbuka)) |
| `DB_TERMINATE_ORPHANED_SESSIONS` | `true` | Apakah server mengakhiri sesi database milik worker isolate (`APP_ISOLATES` lebih dari 1) atau embedded worker yang dibunuhnya atau yang crash; atur `false` di belakang ProxySQL, MaxScale, atau PgBouncer dalam mode transaction atau statement ([Database](database.md#transaksi-yang-tertinggal-terbuka)) |
| `DB_LOG_CONNECTIONS` | `false` | Apakah koneksi database yang dibuka atau ditutup dicatat ke log, pada level `debug`; sejak 1.31.0, sebelumnya kedua baris itu selalu ditulis |
| `CACHE_STORE`, `CACHE_PREFIX` | `process`, `<nama aplikasi>_cache_` | Penyimpanan cache (`process`, dibagi isolate-isolate server melalui coordinator-nya, nilai berbentuk JSON berpindah sebagai JSON, yang bertipe sebagai objek; `memory`, di setiap isolate; `file`, `database`, `redis`; `array` milik Laravel sama dengan `memory`) dan prefix key ([Cache](background.md#cache)) |
| `CACHE_PROCESS_MAX_ENTRIES` | `10000` | Jumlah entri yang disimpan store `process` untuk seluruh server; bila penuh, yang kedaluwarsa dibuang lebih dulu, lalu yang paling lama tidak dipakai, jadi naikkan bila store ini menampung banyak key yang harus bertahan sampai kedaluwarsa (counter per client), atau simpan key itu di `database` atau Redis |
| `JWT_DENYLIST_MAX_ENTRIES` | `100000` | Id JWT yang dicabut yang disimpan untuk seluruh server bila cache store-nya ada di memori, di store tersendiri yang tidak dapat digusur key aplikasi; bila penuh, id yang kedaluwarsa dibuang lebih dulu, dan membuang id yang masih berlaku mencatat peringatan satu kali ([Autentikasi](auth.md)) |
| `CACHE_PROCESS_L1_TTL` | `0` (mati) | Dengan store `process`, berapa lama setiap worker isolate memakai ulang nilai yang dibacanya (`250ms`) sebelum bertanya lagi ke coordinator, tidak pernah lebih lama dari TTL nilai itu sendiri; sesi driver `cache` selalu bertanya ke coordinator. Nilai yang bukan JSON biasa (`List<String>`, sebuah objek) lalu dipakai bersama di dalam satu isolate, bukan disalin: jangan ubah nilai itu setelah menyimpan atau membacanya |
| `CACHE_LIMITER` | coordinator | Penyimpanan cache untuk rate limit (`cache.limiter` dari Laravel); `database` membaginya antarmesin, dengan satu statement per percobaan |
| `QUEUE_CONNECTION` | `sync` | `sync`, `memory`, `database`, atau `redis` ([Redis](redis.md)) |
| `QUEUE_UNIQUE_LOCK_STORE` | `database` atau `redis` sesuai queue-nya, selain itu `process` | Cache store untuk lock unique job; proses `queue:work` harus bisa menjangkaunya |
| `QUEUE_SIGNAL_STORE` | `file` dengan queue database, selain itu lock store | Cache store untuk sinyal `queue:restart` dan `queue:pause`; `database` menjangkau worker di semua mesin |
| `HASH_DRIVER`, `BCRYPT_ROUNDS` | `bcrypt`, `12` | Hashing password (seperti Laravel) |
| `HASH_CONCURRENCY`, `HASH_QUEUE`, `HASH_QUEUE_TIMEOUT` | sisa dari isolate yang dijalankan VM pada saat yang sama, paling banyak bagian prosesor setiap isolate HTTP (2 bila ada beberapa, bagian itu lebih kecil, dan prosesor serta VM memungkinkan) ([Deployment](deployment.md#isolate-yang-berjalan-pada-saat-yang-sama)), `1024`, `30s` | Hash yang berjalan bersamaan (di isolate hangat), hash yang menunggu, dan berapa lama satu hash menunggu sebelum `503` ([Hashing](auth.md#hashing)) |
| `LOG_LEVEL`, `LOG_STACK` | `debug`, `console` | Level terendah yang ditulis, dan channel, dipisah koma (`json` untuk produksi); nama-namanya ada di bawah |
| `HTTP_ACCESS_LOG` | `true` | Satu baris `info` per request (method, path, status, waktu); `false` bila proxy di depan sudah mencatat request. Output log console, JSON, dan file harian tidak pernah memblokir worker: lewat dari 8 MiB yang menunggu, baris dibuang dan dihitung (`log_lines_dropped_total`) |
| `TRUSTED_PROXIES` | tidak diisi (tidak ada) | Proxy yang header `X-Forwarded-*`-nya dipercaya: alamat dan rentang CIDR, dipisah koma, atau `*` untuk semua peer; memasang `TrustProxiesMiddleware`; nilai yang salah menghentikan boot, sejak 1.30.0 ([Deployment](deployment.md#di-belakang-load-balancer)) |
| `TRUSTED_HEADERS` | semua | Header forwarded yang diambil dari proxy tepercaya: `for`, `proto`, `host`, `port`, atau `aws-elb` (`for,proto,port`), sejak 1.30.0 |
| `REQUEST_ID_TRUST_HEADER` | tidak diisi (mati) | Header tempat proxy tepercaya mengirim request id-nya (`X-Request-Id`), yang lalu menjadi id request: hanya dari peer yang dipercaya `TrustProxiesMiddleware`, hanya 8 sampai 128 karakter `A-Za-z0-9._-`, sejak 1.29.0 ([Operasional](operations.md#request-id-dan-trace-context)) |
| `SHUTDOWN_TIMEOUT`, `HTTP_REQUEST_TIMEOUT` | `30s`, `30s` | Graceful shutdown dan timeout handler |
| `HTTP_CANCEL_ON_TIMEOUT` | `observe` | Apa yang terjadi pada pekerjaan request yang dijawab `503` saat timeout: `observe` membiarkannya terus berjalan, lalu mencatat dan menghitung apa yang ditunggunya; `enforce` juga membatalkannya ([Operasional](operations.md#request-yang-melewati-timeout)), sejak 1.31.0. `dartisan new` menulis `enforce` ke `.env`. Nilai lain menghentikan boot |
| `SHUTDOWN_DRAIN_DELAY` | `0s` | Berapa lama penghentian tetap menerima koneksi, dengan `/up/ready` menjawab `503`, sebelum menutup port: isi dengan interval health check proxy atau load balancer, agar request yang dikirimnya sebelum menyadarinya dijawab, bukan di-reset ([Operasional](operations.md#graceful-shutdown)) |
| `SHUTDOWN_REPORT_FORCED` | `false` | `true` membuat server berakhir dengan exit code 13, bukan 0, bila penghentiannya memutus request atau job di akhir `SHUTDOWN_TIMEOUT`, sejak 1.36.0 ([Deployment](deployment.md#shutdown-yang-rapi-dan-deploy-bergilir)) |
| `SERVER_SWAP` | `false` | `true` membuat server satu proses bisa [berganti ke rilis baru](deployment.md#satu-proses-yang-bisa-swap) saat menerima `SIGHUP`, seperti server `APP_PROCESSES`: proses kedua yang menjalankannya, dan proxy mencantumkan `APP_PORT` dan `APP_PORT + 1`, sejak 1.36.0 |
| `SERVER_READY_TIMEOUT` | `30s` | Berapa lama worker isolate (`APP_ISOLATES` di atas 1) atau proses `APP_PROCESSES` boleh mem-boot aplikasi sampai siap, saat server start, setelah dijalankan ulang, dan saat swap; harus lebih dari 0 ([Deployment](deployment.md#konkurensi)) |
| `SERVER_MEMORY_WARN_PERCENT`, `SERVER_MEMORY_RESTART_PERCENT`, `SERVER_MEMORY_FAIL_READINESS` | `80`, `0` (mati), `false` | Sejak bagian ini dari batas memori container, server mencatat peringatan, melakukan drain dan keluar dengan kode 12 untuk dijalankan lagi (`APP_PROCESSES`: mengganti satu proses), dan, hanya bila ada instance lain, menggagalkan `/up/ready` sejak peringatan itu, sejak 1.31.0 ([Operasional](operations.md#mendekati-batas-memori)) |
| `MEMORY_GIVE_BACK` | `true` | Server, `queue:work`, `schedule:work`, dan `horizon` meminta glibc mengembalikan memori buffer besar ke sistem begitu dilepas; `false` membiarkan glibc seperti bawaannya, sejak 1.36.0 ([Deployment](deployment.md#vps-dengan-systemd-dan-caddy)) |
| `HTTP_IDLE_TIMEOUT` | `60s` | Koneksi keep-alive yang menganggur selama ini di antara request ditutup oleh server. Pada `dart:io`, nilai ini juga mengakhiri koneksi yang bagian awal request-nya (baris request dan header) belum lengkap, setelah 1 sampai 2 kali nilainya: pasang [reverse proxy](deployment.md#topologi) di depannya, atau turunkan nilainya. Di dalam request, body yang tidak dibaca aplikasi tidak ditunggu: server langsung menjawab (setelah paling lama 1 detik untuk body sampai 256 KiB, agar koneksi tetap terbuka) dan menutup koneksi jika body belum tiba. Klien yang tidak mengambil apa pun dari jawaban seperti itu diputus setelah `HTTP_SEND_TIMEOUT`, atau setelah nilai ini bila setelan itu `0`; untuk jawaban sampai 64 KB setelah satu detik |
| `HTTP_SEND_TIMEOUT` | `300s` | Klien yang tidak mengambil apa pun dari jawabannya selama ini, sementara sebagian jawaban itu masih menunggu, diputus dan request-nya berakhir, sejak 1.37.0; `0` berarti tanpa batas. Waktunya dihitung dari byte terakhir yang diambil klien, bukan dari awal jawaban. Yang sudah diambil sistem server tetapi belum dikonfirmasi klien juga masih menunggu, jadi stream yang terus mengirim potongan kecil tidak membuat klien seperti itu dipertahankan. Stream yang seluruh kirimannya sudah diterima klien tidak diputus, berapa pun lama sumbernya diam, begitu juga WebSocket, yang punya [batasnya sendiri](responses.md). Sistem klien bisa mengonfirmasi beberapa megabyte sekaligus, di Windows 2 MiB, dan di antaranya tidak mengonfirmasi apa pun: dengan 300 detik, klien yang mengambil kurang dari sekitar 7 KB per detik bisa diputus, dan nilai yang lebih pendek memutus klien yang lebih cepat dari itu. Server memeriksanya sekali per detik dan menghitung jumlah pemeriksaannya, jadi klien biasanya diputus sampai dua detik lebih lambat dari nilai setelan, dan lebih lambat lagi bila isolate sedang sibuk. Dalam pengujian kami, klien di Windows yang membaca 16 KB/s 68 detik tidak mengonfirmasi satu byte pun, dan yang membaca 8 KB/s tiga setengah menit. Pada `dart:io` batas ini hanya berlaku di Linux, satu-satunya sistem yang memberi tahu berapa byte yang sudah sampai (sebelum 4.6 tidak untuk klien yang sudah tidak punya ruang): di sistem lain klien yang tidak mengambil apa pun tetap ditunggu, kecuali untuk jawaban di memori (bukan stream, bukan file) yang lebih dari 64 KB dan tidak menunggu sisa body request: body yang tidak dibaca aplikasi dan belum tiba, atau yang ditolak saat sedang dibaca. Setiap klien yang jawabannya dihentikan `dart:io` karena ini dicatat sebagai `Failed to write response` dan dihitung di `http_response_write_failures_total`. Jawaban yang sudah diambil seluruhnya oleh sistem server, yang bisa berukuran beberapa megabyte, dihitung sebagai terkirim dan request-nya selesai, berapa pun yang diambil klien setelah itu; access log mencatat status yang sudah dikirim, misalnya `200`, dan `core` tidak mencatat maupun menghitungnya. `core` dari engine native mendahulukan `HTTP_NATIVE_SEND_TIMEOUT` ([Deployment](deployment.md#core-milik-daravel-sendiri)); `relic` tidak punya setelan seperti ini |
| `HTTP_MAX_BODY` | `52428800` (50 MiB) | Batas body yang dimiliki setiap request sejak awal (`413` di atasnya; `0` untuk tanpa batas). Body JSON dan form mendapat batas sendiri yang lebih rendah, di bawah. `BodyLimitsMiddleware` tidak pernah melampauinya; `bodyLimit` pada route boleh |
| `HTTP_MAX_JSON_BODY` | `1048576` (1 MiB) | Body JSON terbesar (`application/json` dan `+json`), sejak 1.28.0; tidak pernah di atas `HTTP_MAX_BODY`. `BodyLimitsMiddleware` menggantinya dengan batasnya sendiri (juga yang lebih besar, tetapi tidak pernah di atas `HTTP_MAX_BODY`); `bodyLimit` pada route mengganti semuanya dan boleh lebih besar daripada `HTTP_MAX_BODY`. `0` membuat JSON tanpa batas sendiri (hanya `HTTP_MAX_BODY`), seperti sebelum 1.28.0: satu body besar lalu membuat worker mengurai dan memvalidasi seluruhnya (lihat catatan rilis) |
| `HTTP_MAX_FORM_BODY` | `1048576` (1 MiB) | Sama, untuk body `application/x-www-form-urlencoded` |
| `HTTP_MAX_INPUT_VARS` | `1000` | Jumlah maksimum pasangan tidak kosong pada query string dan form URL-encoded, dihitung terpisah; input berlebih ditolak dengan `400` saat dibaca. `0` berarti tanpa batas: field satu form lalu bisa menyibukkan server lama; nilai negatif adalah galat saat boot. Multipart memakai `HTTP_MULTIPART_MAX_PARTS` |
| `HTTP_JSON_MAX_DEPTH` | `512` | Kedalaman body JSON, dengan arti `$depth` pada `json_decode` PHP, sehingga body terbaca seperti di Laravel: array dan objek yang bersarang 511 tingkat terbaca, 512 tingkat atau lebih menjadi input kosong (validasi berjalan atas input kosong, `422` untuk `required`), bukan `400`. Dihitung pada byte sebelum di-decode; body form dan multipart tidak terpengaruh. Body JSON yang rusak menjadi `400` (`Malformed JSON body`), perbedaan yang disengaja: Laravel membacanya sebagai input kosong. Begitu pula, sejak 1.34.1, body dengan objek yang kunci-kuncinya bertabrakan di dalam map jauh melebihi kebetulan; untuk teks seperti itu yang di-decode aplikasi sendiri ada `decodeUntrustedJson(bytes)` dan `decodeUntrustedJsonText(text)`. `0` untuk tanpa batas |
| `HTTP_MAX_HEADER_BYTES` | `32768` (32 KiB) | Baris request dan seluruh header; di atasnya `431 Request Header Fields Too Large` sebelum routing, juga untuk handshake WebSocket (`0` untuk tanpa batas). Ini membatasi apa yang diurai aplikasi, bukan apa yang dibaca `dart:io` (sampai 1 MiB) |
| `HTTP_MAX_HEADER_LINE_BYTES` | `16384` (16 KiB) | Satu header, nama dan nilainya; `431` di atasnya (`0` untuk tanpa batas). Bawaan nginx adalah 8 KiB per baris |
| `HTTP_MAX_HEADERS` | `100` | Jumlah header, seperti `LimitRequestFields` Apache; `431` di atasnya (`0` untuk tanpa batas) |
| `HTTP_MULTIPART_MAX_PARTS` | `1000` | Jumlah part dalam satu body multipart; `400` di atasnya (PHP menyimpan part yang sudah terbaca lalu berhenti; Daravel menolak). `0` untuk tanpa batas: part satu body lalu bisa menyibukkan server lama |
| `HTTP_MULTIPART_MAX_FILES` | `20` | Jumlah file dalam satu body multipart, seperti `max_file_uploads` PHP; `400` di atasnya. `0` untuk tanpa batas |
| `HTTP_MULTIPART_MAX_FIELD_BYTES` | `1048576` (1 MiB) | Nilai satu field; `413` di atasnya. `0` untuk tanpa batas |
| `HTTP_MULTIPART_MAX_PART_HEADER_BYTES` | `16384` (16 KiB) | Blok header satu part, seperti busboy; `400` di atasnya, sebelum di-buffer. `0` untuk tanpa batas |
| `HTTP_MULTIPART_MAX_PART_HEADERS` | `100` | Baris header satu part; `400` di atasnya. `0` untuk tanpa batas |
| `HTTP_MAX_QUEUE_DELAY`, `HTTP_MAX_IN_FLIGHT` | `500ms` di production, mati di tempat lain (`0` atau `off` mematikannya), mati | [Load shedding](deployment.md#load-shedding): `503` untuk request yang akan menunggu worker-nya selama ini, kecuali dalam [burst](deployment.md#burst-dan-badai) yang segera berlalu; selama query worker terus menunggu selama ini untuk koneksi database dari pool; atau di atas sekian request sekaligus |
| `HTTP_MAX_CONCURRENCY` | `auto` | [Konkurensi handler](deployment.md#konkurensi-handler): jumlah request terbanyak yang handler-nya dijalankan satu worker sekaligus; sisanya menunggu giliran. Dengan `auto` tiap worker menentukannya sendiri, dan batas pilihannya tidak lagi menghitung handler yang sudah diberi 100 koneksi (batas atasnya tetap menghitungnya); sebuah angka menetapkannya, `0` atau `off` mematikannya |
| `DARAVEL_ENGINE` | `io` | Yang membaca dan menulis HTTP: `io` adalah `dart:io`; `native` adalah [engine native](deployment.md#engine-http-native-eksperimental) dari `daravel_native`, eksperimental, setelah aplikasi mendaftarkannya dengan `withNativeEngine()`. Nilai lain membuat server tidak mau start. Setelannya sendiri, `HTTP_NATIVE_BACKEND` (tidak diisi: `core` bila build-nya punya library itu, selain itu `relic`), `HTTP_NATIVE_CHUNKED_BODIES` (`false`), `HTTP_NATIVE_INLINE_BODY` (1 MiB), `HTTP_NATIVE_MAX_CONNECTIONS` (`0`, tanpa batas), dan `HTTP_NATIVE_SEND_TIMEOUT` (tidak diisi: `HTTP_SEND_TIMEOUT` yang berlaku), dijelaskan di sana |
| `HTTP_COMPRESS_OFFLOAD_WAIT` | `2s` | Berapa lama body 1 MiB atau lebih menunggu isolate worker bagi `CompressResponseMiddleware`, termasuk waktu untuk menjalankan worker baru; lewat dari itu body dikirim tanpa kompresi. `0` tidak pernah menunggu worker yang sibuk, hanya worker yang baru dijalankannya, berapa pun lamanya ([Kompresi](responses.md#caching-dan-kompresi)) |
| `SERVER_EMBED_QUEUE`, `SERVER_EMBED_SCHEDULER` | `false` | Queue worker dan scheduler di dalam proses server |
| `SERVER_EMBED_QUEUE_WORKERS` | tidak ada (satu worker pada `SERVER_EMBED_QUEUES`) | [Queue worker tertanam](deployment.md#satu-proses-queue-dan-scheduler-tertanam) per grup queue: `webhooks,messages;media*2` |

`LOG_CHANNEL` (`stack`) dan `LOG_STACK` menerima nama-nama ini:

| Channel | Yang ditulis |
|---|---|
| `console` | Baris untuk dibaca: peringatan ke atas ke stderr, sisanya ke stdout |
| `json` | Satu objek JSON per baris, ke stdout |
| `daily` | `daravel-2026-12-28.log` di `LOG_PATH` (`storage/logs`), satu objek JSON per baris, satu file per hari, sebanyak `LOG_DAILY_DAYS` (`14`) |
| `single` | `daravel.log` di `LOG_PATH`, satu file yang terus membesar sampai ada yang merotasinya (`logrotate`); sejak 1.35.0 |
| `stderr`, `errorlog` | Seperti `console`, tetapi semua level ke stderr; sejak 1.35.0 |
| `stack` | Ke semua channel di `LOG_STACK` |
| `null` | Tidak ada |

Nama lain di `config/logging.php` Laravel tidak lagi menghentikan boot sejak
1.35.0. `emergency` sama dengan `single`. Daravel tidak punya `slack`,
`papertrail`, atau `syslog`: di samping channel yang menulis, ketiganya
dilewati; selain itu barisnya ke stderr, dan sebuah peringatan saat boot
menyebutkan yang mana. `LOG_STDERR_FORMATTER` dan variabel `LOG_SLACK_*` tidak
dibaca.

`dartisan doctor` mengecek konfigurasi dan koneksi database;
`doctor --production` memperlakukan peringatan sebagai kegagalan dan
mewajibkan `APP_ENV=production`, karena pemeriksaan yang hanya berlaku di
sana akan terlewati tanpanya. Dengan `APP_ENV=production`, `APP_KEY` yang
kosong adalah error (server tidak mau start tanpanya), `HASH_VERIFY=false`, `BCRYPT_ROUNDS` di bawah 10, `HTTP_MAX_BODY=0`, `HTTP_MAX_JSON_BODY=0` atau `HTTP_MAX_FORM_BODY=0` (tanpa `BodyLimitsMiddleware`) dan `HTTP_JSON_MAX_DEPTH` bernilai `0` atau di atas 1 024 (body JSON sedalam beberapa ribu tingkat bisa membuat stack meluap)
adalah peringatan, sedangkan `APP_URL` yang masih `http`,
`HASH_DRIVER=pbkdf2` dan rahasia di `.env` polos adalah catatan. Guard default
(`AUTH_GUARD`, `token` bila tidak diisi) yang tidak didaftarkan `withAuth` adalah
peringatan, dan catatan dengan `--production`. Pool koneksi yang bisa membuka
lebih dari 80% `max_connections` server adalah peringatan. Saran tuning (satu
isolate di mesin dengan core lebih banyak, `LOG_LEVEL` di bawah `warning`,
file SQLite yang dipakai bersama beberapa isolate) dicetak sebagai `[note]`
dan tidak pernah menggagalkan; begitu pula `.env` yang tidak ada saat `APP_ENV` berasal dari
environment OS, seperti di container.
